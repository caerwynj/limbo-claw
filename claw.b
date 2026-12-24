implement Agent;

#
# Claw — Minimal FreeHand-style Limbo agent for Inferno OS.
#
# Principles (inspired by Microsoft Research's FreeHand):
#   1. Single tool: `shell` (Inferno sh) over the live 9P namespace.
#   2. Ultra-minimal descriptive runtime prompt (no rigid workflows).
#   3. Self-managed context: live turns live as files in /n/llm/<conn>/messages/
#      (the model can inspect, rm, or `echo 'trim keep N' > /n/llm/<conn>/ctl`).
#   4. Live meter appended to each tool result (turns, context %, cost, elapsed).
#   5. Persistent SQLite3 transcript log via emu's built-in $Sqlite module.
#
# Usage: claw [-q] [-d dbpath] [llmconn]
#

include "sys.m";
	sys: Sys;
include "draw.m";
include "bufio.m";
	bufio: Bufio;
	Iobuf: import bufio;
include "string.m";
	str: String;
include "json.m";
	json: JSON;
	JValue: import json;
include "sh.m";
	sh: Sh;
include "sqlite.m";
	sqlite: Sqlite;

Agent: module
{
	init: fn(ctxt: ref Draw->Context, argv: list of string);
};

Message: adt
{
	role:    string;
	content: string;
};

Skill: adt
{
	name:          string;
	description:   string;
	trigger:       string;
	userinvocable: int;
	body:          string;
	path:          string;
};

ToolCall: adt
{
	id:   string;
	name: string;
	args: ref JValue;
};

llmconn: string = "0";
model_name: string = "";
max_context: int = 1024*64;
price_prompt: real = 0.0;
price_completion: real = 0.0;
skills: list of ref Skill = nil;
quietmode: int = 0;
use_native_tools: int = 0;

# Session metering
start_ms: int = 0;
turn_count: int = 0;
cum_in_toks: int = 0;
cum_out_toks: int = 0;
cum_cost: real = 0.0;

# SQLite3 transcript database
dbpath: string = "transcript.db";
dbconn: ref Sqlite->Conn;
session_id: int = 0;

logf(s: string)
{
	if(quietmode)
		sys->fprint(sys->fildes(2), "%s", s);
	else
		sys->print("%s", s);
}

init(ctxt: ref Draw->Context, argv: list of string)
{
	sys = load Sys Sys->PATH;
	bufio = load Bufio Bufio->PATH;
	str = load String String->PATH;
	json = load JSON JSON->PATH;
	json->init(bufio);
	sh = load Sh Sh->PATH;
	sqlite = load Sqlite Sqlite->PATH;

	start_ms = sys->millisec();

	if(argv != nil)
		argv = tl argv;
	while(argv != nil && len hd argv > 1 && (hd argv)[0] == '-') {
		opt := hd argv;
		argv = tl argv;
		if(opt == "-q")
			quietmode = 1;
		else if(opt == "-d" && argv != nil) {
			dbpath = hd argv;
			argv = tl argv;
		}
	}
	if(argv != nil) {
		llmconn = hd argv;
	} else {
		cfd := sys->open("/n/llm/clone", Sys->OREAD);
		if(cfd == nil) {
			logf(sys->sprint("Error: Could not open /n/llm/clone: %r\n"));
			return;
		}
		buf := array[32] of byte;
		n := sys->read(cfd, buf, len buf);
		if(n > 0)
			llmconn = trimws(string buf[0:n]);
		else {
			logf("Error reading /n/llm/clone\n");
			return;
		}
		logf("Acquired active session connection from clone.\n");
	}

	logf(sys->sprint("Starting Claw on /n/llm/%s (transcript db: %s)\n", llmconn, dbpath));

	fetch_info();
	load_skills();
	db_init();

	use_native_tools = (sys->stat(sys->sprint("/n/llm/%s/tools", llmconn)).t0 >= 0 &&
		sys->stat(sys->sprint("/n/llm/%s/messages", llmconn)).t0 >= 0);

	sys_prompt := build_system_prompt();
	if(use_native_tools) {
		send_reset();
		if(!setup_native_session(sys_prompt)) {
			logf("Warning: native llmfs session setup failed; falling back to data mode.\n");
			use_native_tools = 0;
		}
	}

	agent_loop(ctxt, sys_prompt);
	db_close();
}

trimws(s: string): string
{
	while(len s > 0 && (s[0] == ' ' || s[0] == '\t' || s[0] == '\n' || s[0] == '\r'))
		s = s[1:];
	while(len s > 0 && (s[len s - 1] == ' ' || s[len s - 1] == '\t' || s[len s - 1] == '\n' || s[len s - 1] == '\r'))
		s = s[:len s - 1];
	return s;
}

fetch_info()
{
	fd := sys->open("/n/llm/info", Sys->OREAD);
	if(fd == nil)
		return;

	buf := array[2048] of byte;
	n := sys->read(fd, buf, len buf);
	if(n <= 0)
		return;
	content := string buf[0:n];
	(nil, lines) := sys->tokenize(content, "\n");
	for(; lines != nil; lines = tl lines) {
		line := hd lines;
		(k, vr) := str->splitstrl(line, ":");
		if(vr == nil || len vr <= 1)
			continue;
		v := trimws(vr[1:]);
		case k {
		"model" =>
			model_name = v;
		"context_length" =>
			max_context = int v;
			logf(sys->sprint("Loaded model %s (context_length: %d)\n", model_name, max_context));
		"pricing_prompt" =>
			price_prompt = real v;
		"pricing_completion" =>
			price_completion = real v;
		}
	}
}

# --- SQLite3 transcript persistence ($Sqlite) ---------------------------

db_exec(sql: string): int
{
	if(dbconn == nil)
		return 0;
	(stmt, rc) := sqlite->prepare(dbconn, sql);
	if(rc != Sqlite->OK || stmt == nil) {
		logf(sys->sprint("[sqlite] prepare failed (rc=%d): %s\n", rc, sql));
		return 0;
	}
	src := sqlite->step(stmt);
	sqlite->finalize(stmt);
	return src == Sqlite->DONE || src == Sqlite->ROW;
}

db_init()
{
	if(sqlite == nil) {
		logf("[sqlite] $Sqlite module unavailable; transcript logging disabled.\n");
		return;
	}
	(conn, rc) := sqlite->open(dbpath);
	if(rc != Sqlite->OK || conn == nil) {
		logf(sys->sprint("[sqlite] open %s failed (rc=%d)\n", dbpath, rc));
		return;
	}
	dbconn = conn;

	db_exec(
		"CREATE TABLE IF NOT EXISTS sessions (" +
		"id INTEGER PRIMARY KEY AUTOINCREMENT, " +
		"started_ms INTEGER, " +
		"model TEXT, " +
		"llmconn TEXT, " +
		"mode TEXT)"
	);
	db_exec(
		"CREATE TABLE IF NOT EXISTS turns (" +
		"id INTEGER PRIMARY KEY AUTOINCREMENT, " +
		"session_id INTEGER, " +
		"turn_index INTEGER, " +
		"ts_ms INTEGER, " +
		"role TEXT, " +
		"content TEXT, " +
		"tool_calls TEXT, " +
		"tool_call_id TEXT, " +
		"finish_reason TEXT, " +
		"elapsed_ms INTEGER, " +
		"est_tokens INTEGER, " +
		"est_cost REAL)"
	);
	db_exec(
		"CREATE VIRTUAL TABLE IF NOT EXISTS turns_fts USING fts5(" +
		"role, content, tool_calls, content='turns', content_rowid='id')"
	);
	db_exec(
		"CREATE TRIGGER IF NOT EXISTS turns_ai AFTER INSERT ON turns BEGIN " +
		"INSERT INTO turns_fts(rowid, role, content, tool_calls) " +
		"VALUES (new.id, new.role, new.content, new.tool_calls); END"
	);

	mode := "interactive";
	if(quietmode)
		mode = "voice";

	(stmt, prc) := sqlite->prepare(dbconn,
		"INSERT INTO sessions (started_ms, model, llmconn, mode) VALUES (?, ?, ?, ?)");
	if(prc == Sqlite->OK && stmt != nil) {
		sqlite->bind_int(stmt, 1, start_ms);
		sqlite->bind_text(stmt, 2, model_name);
		sqlite->bind_text(stmt, 3, llmconn);
		sqlite->bind_text(stmt, 4, mode);
		sqlite->step(stmt);
		sqlite->finalize(stmt);
	}

	(qstmt, qrc) := sqlite->prepare(dbconn, "SELECT last_insert_rowid()");
	if(qrc == Sqlite->OK && qstmt != nil) {
		if(sqlite->step(qstmt) == Sqlite->ROW)
			session_id = sqlite->column_int(qstmt, 0);
		sqlite->finalize(qstmt);
	}
	logf(sys->sprint("[sqlite] session %d opened in %s\n", session_id, dbpath));
}

db_log_turn(turn_idx: int, role, content, tool_calls, tool_call_id, finish_reason: string, elapsed_ms, est_toks: int, cost: real)
{
	if(dbconn == nil)
		return;
	(stmt, rc) := sqlite->prepare(dbconn,
		"INSERT INTO turns (session_id, turn_index, ts_ms, role, content, tool_calls, tool_call_id, finish_reason, elapsed_ms, est_tokens, est_cost) " +
		"VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)");
	if(rc != Sqlite->OK || stmt == nil)
		return;
	if(content == nil)
		content = "";
	if(tool_calls == nil)
		tool_calls = "";
	if(tool_call_id == nil)
		tool_call_id = "";
	if(finish_reason == nil)
		finish_reason = "";
	sqlite->bind_int(stmt, 1, session_id);
	sqlite->bind_int(stmt, 2, turn_idx);
	sqlite->bind_int(stmt, 3, sys->millisec());
	sqlite->bind_text(stmt, 4, role);
	sqlite->bind_text(stmt, 5, content);
	sqlite->bind_text(stmt, 6, tool_calls);
	sqlite->bind_text(stmt, 7, tool_call_id);
	sqlite->bind_text(stmt, 8, finish_reason);
	sqlite->bind_int(stmt, 9, elapsed_ms);
	sqlite->bind_int(stmt, 10, est_toks);
	sqlite->bind_real(stmt, 11, cost);
	sqlite->step(stmt);
	sqlite->finalize(stmt);
}

db_close()
{
	if(dbconn != nil) {
		sqlite->close(dbconn);
		dbconn = nil;
	}
}

# --- Prompt & Skills ----------------------------------------------------

build_system_prompt(): string
{
	soul := read_clawfile("SOUL.md");
	if(soul == nil || len soul == 0) {
		soul =
			"You are Claw, an agent running inside a minimal Inferno OS loop: one loop sends this conversation to you, executes the `shell` commands you call, and returns their stdout and stderr. Nothing else is decided for you.\n\n" +
			"Tool: `shell` (Inferno sh). Everything in Inferno is a file in the 9P namespace (/mnt/registry, /n/*, /lib, /man). Use single quotes '...' (not double quotes) in Inferno sh for strings containing `=` or `#`.";
	}

	runtime := sys->sprint(
		"\n\nYour editable live context is stored in /n/llm/%s/messages/ (numbered turn directories 0, 1, ... each containing role, content, tool_calls, and tool_call_id) and /n/llm/%s/system. The framework writes each turn there. You can edit any turn's content file to shorten or reorganize it, delete turns with `rm /n/llm/%s/messages/<n>`, or drop oldest turns with `echo 'trim keep N' > /n/llm/%s/ctl`; whatever is in /n/llm/%s/messages/ is what gets sent next. Good context management reduces overhead and removes irrelevant information so you can stay focused and do better work. Full verbatim history across this and prior sessions is also archived in SQLite3 + FTS5 at %s (tables: sessions, turns, turns_fts), searchable anytime with `sqlite3 %s \"SELECT rowid, role, content FROM turns_fts WHERE turns_fts MATCH '...' ORDER BY bm25(turns_fts) LIMIT 10\"`.\n\n" +
		"After each turn the framework appends one line with the turn number, the current context size, cumulative tokens and cost so far, and elapsed time (e.g. `[turn=3 ctx=~1200/%d (0%%) tok=~2400in+180out cost=~$0.00031 elapsed=4.2s]`). When the task is done, reply without calling a tool: that reply ends the task, so say what was produced and where.",
		llmconn, llmconn, llmconn, llmconn, llmconn, dbpath, dbpath, max_context
	);

	idx := "";
	if(skills != nil) {
		idx = "\n\nReference guides in /lib/claw/skills/ (read with `cat` when relevant):\n";
		for(ss := skills; ss != nil; ss = tl ss) {
			sk := hd ss;
			idx += sys->sprint("- %s — %s\n", sk.path, sk.description);
		}
	}

	voice := "";
	if(quietmode)
		voice = "\n\nVoice mode: run any `shell` commands needed first, then give your final reply as 1 to 3 concise plain spoken sentences with no markdown, asterisks, or bullet points.\n";

	if(use_native_tools)
		return soul + runtime + idx + voice;

	proto := "\n\nTo call `shell`, output a single JSON block:\n```json\n{\"name\": \"shell\", \"arguments\": {\"command\": \"ls /n\"}}\n```\n";
	return soul + runtime + idx + voice + proto;
}

read_clawfile(name: string): string
{
	(c1, e1) := read_all("/lib/claw/" + name);
	if(e1 == nil && c1 != nil && len c1 > 0)
		return c1;
	(c2, e2) := read_all("./" + name);
	if(e2 == nil && c2 != nil && len c2 > 0)
		return c2;
	return nil;
}

load_skills()
{
	dir := "/lib/claw/skills";
	fd := sys->open(dir, Sys->OREAD);
	if(fd == nil) {
		dir = "./skills";
		fd = sys->open(dir, Sys->OREAD);
		if(fd == nil)
			return;
	}

	paths: list of string = nil;
	for(;;) {
		(n, a) := sys->dirread(fd);
		if(n <= 0)
			break;
		for(i := 0; i < len a; i++) {
			nm := a[i].name;
			nl := len nm;
			if(nl > 3 && nm[nl-3:] == ".md")
				paths = (dir + "/" + nm) :: paths;
		}
	}

	count := 0;
	names := "";
	for(; paths != nil; paths = tl paths) {
		sk := load_skill_file(hd paths);
		if(sk != nil) {
			skills = sk :: skills;
			if(count > 0)
				names += ", ";
			names += sk.name;
			count++;
		}
	}
	if(count > 0)
		logf(sys->sprint("Discovered %d guides in %s: %s\n", count, dir, names));
}

load_skill_file(path: string): ref Skill
{
	(content, err) := read_all(path);
	if(err != nil || content == nil)
		return nil;

	base := path;
	j := len base - 1;
	while(j >= 0 && base[j] != '/')
		j--;
	base = base[j+1:];
	if(len base > 3 && base[len base - 3:] == ".md")
		base = base[0:len base - 3];

	name := base;
	description := "";
	trigger := "";
	userinvocable := 0;
	body := content;

	if(len content >= 4 && content[0:4] == "---\n") {
		rest := content[4:];
		(head, tail) := str->splitstrl(rest, "\n---\n");
		if(tail != nil && len tail > 0) {
			body = tail[5:];
			(nil, lines) := sys->tokenize(head, "\n");
			for(; lines != nil; lines = tl lines) {
				line := hd lines;
				(k, vr) := str->splitstrl(line, ":");
				if(vr != nil && len vr > 0) {
					v := trimws(vr[1:]);
					case k {
					"name" =>
						if(len v > 0)
							name = v;
					"description" =>
						description = v;
					"trigger" =>
						trigger = v;
					"user-invocable" or "user_invocable" =>
						if(v == "true" || v == "1" || v == "yes")
							userinvocable = 1;
					}
				}
			}
		}
	}
	return ref Skill(name, description, trigger, userinvocable, body, path);
}

find_skill(name: string): ref Skill
{
	for(ss := skills; ss != nil; ss = tl ss)
		if((hd ss).name == name)
			return hd ss;
	return nil;
}

# --- Meter --------------------------------------------------------------

estimate_context_tokens(): int
{
	if(!use_native_tools)
		return 0;
	base := sys->sprint("/n/llm/%s", llmconn);
	chars := 0;
	(sp, nil) := read_all(base + "/system");
	if(sp != nil)
		chars += len sp;

	mdir := base + "/messages";
	fd := sys->open(mdir, Sys->OREAD);
	if(fd == nil)
		return chars / 4;
	for(;;) {
		(n, a) := sys->dirread(fd);
		if(n <= 0)
			break;
		for(i := 0; i < len a; i++) {
			nm := a[i].name;
			if(nm == "clone")
				continue;
			(c, nil) := read_all(mdir + "/" + nm + "/content");
			if(c != nil)
				chars += len c + 24;
			(tc, nil) := read_all(mdir + "/" + nm + "/tool_calls");
			if(tc != nil)
				chars += len tc;
		}
	}
	return chars / 4;
}

format_meter(ctx_toks: int): string
{
	elapsed_s := real (sys->millisec() - start_ms) / 1000.0;
	pct := 0;
	if(max_context > 0)
		pct = (ctx_toks * 100) / max_context;
	return sys->sprint("[turn=%d ctx=~%d/%d (%d%%) tok=~%din+%dout cost=~$%.5f elapsed=%.1fs]",
		turn_count, ctx_toks, max_context, pct, cum_in_toks, cum_out_toks, cum_cost, elapsed_s);
}

# --- Main Agent Loop ----------------------------------------------------

agent_loop(ctxt: ref Draw->Context, sys_prompt: string)
{
	stdin := bufio->fopen(sys->fildes(0), Sys->OREAD);
	history: list of ref Message = nil;

	for(;;) {
		if(!quietmode)
			sys->print("\n> ");
		input := stdin.gets('\n');
		if(input == nil)
			break;
		if(len input > 0 && input[len input - 1] == '\n')
			input = input[0:len input - 1];
		if(input == "exit" || input == "quit")
			break;
		if(len input == 0)
			continue;

		# Local shell escape
		if(input[0] == '!') {
			err := sh->system(ctxt, input[1:]);
			if(err != nil)
				logf(sys->sprint("! %s\n", err));
			continue;
		}

		# Reset conversation context
		if(input == "/reset") {
			send_reset();
			history = nil;
			if(use_native_tools)
				setup_native_session(sys_prompt);
			logf("[reset]\n");
			continue;
		}

		# User-invocable /skill shortcut
		if(input[0] == '/') {
			rest := input[1:];
			sp := 0;
			while(sp < len rest && rest[sp] != ' ' && rest[sp] != '\t')
				sp++;
			sname := rest[0:sp];
			sargs := "";
			if(sp < len rest)
				sargs = rest[sp+1:];
			sk := find_skill(sname);
			if(sk == nil || !sk.userinvocable) {
				logf(sys->sprint("No invocable skill '%s'.\n", sname));
				continue;
			}
			input = "[/skill: " + sk.name + "]\n" + sk.body;
			if(len sargs > 0)
				input += "\n\nArgs: " + sargs;
		}

		if(use_native_tools) {
			ut := alloc_turn();
			if(ut < 0) {
				logf("Error: could not allocate llmfs turn\n");
				continue;
			}
			write_field(ut, "role", "user");
			write_field(ut, "content", input);
			turn_count++;
			db_log_turn(ut, "user", input, "", "", "", 0, len input / 4, cum_cost);

			for(;;) {
				t0 := sys->millisec();
				prompt_toks := estimate_context_tokens();
				asst := next_free_turn();
				err := write_full(sys->sprint("/n/llm/%s/ctl", llmconn), "send");
				if(err != nil) {
					logf(sys->sprint("Error: ctl send failed: %s\n", err));
					break;
				}
				finish := read_field(asst, "finish_reason");
				content := read_field(asst, "content");
				tc_text := "";
				if(finish == "tool_calls")
					tc_text = read_field(asst, "tool_calls");

				dt := sys->millisec() - t0;
				comp_toks := (len content + len tc_text) / 4;
				cum_in_toks += prompt_toks;
				cum_out_toks += comp_toks;
				cum_cost += real prompt_toks * price_prompt + real comp_toks * price_completion;
				turn_count++;
				ctx_now := estimate_context_tokens();
				db_log_turn(asst, "assistant", content, tc_text, "", finish, dt, ctx_now, cum_cost);

				if(finish == "tool_calls") {
					(calls, perr) := parse_tool_calls(tc_text);
					if(perr != nil) {
						logf(sys->sprint("[tool_calls parse error: %s]\n", perr));
						break;
					}
					for(cl := calls; cl != nil; cl = tl cl) {
						call := hd cl;
						cmd := get_string_arg(call.args, "command");
						timeout := get_int_arg(call.args, "timeout", 0);
						logf(sys->sprint("[shell] %s\n", cmd));
						t1 := sys->millisec();
						res := "";
						if(call.name == "shell" && cmd != nil)
							res = tool_shell(ctxt, cmd, timeout);
						else
							res = sys->sprint("Error: only `shell` tool is available (got %q)", call.name);
						res_dt := sys->millisec() - t1;
						meter := format_meter(estimate_context_tokens());
						res_with_meter := res + "\n" + meter;
						logf(sys->sprint("%s\n", meter));

						tt := alloc_turn();
						if(tt < 0) {
							logf("Error: could not allocate tool turn\n");
							break;
						}
						write_field(tt, "role", "tool");
						write_field(tt, "tool_call_id", call.id);
						write_field(tt, "content", res_with_meter);
						turn_count++;
						db_log_turn(tt, "tool", res, "", call.id, "", res_dt, estimate_context_tokens(), cum_cost);
					}
					continue;
				}

				if(quietmode) {
					sys->print("%s\n<<<CLAW_END>>>\n", content);
					logf(sys->sprint("%s\n", format_meter(ctx_now)));
				} else {
					sys->print("%s\n%s\n", content, format_meter(ctx_now));
				}
				break;
			}
			continue;
		}

		# Fallback single-file /n/llm/<conn>/data mode
		history = append_msg(history, ref Message("user", input));
		turn_count++;
		db_log_turn(turn_count, "user", input, "", "", "", 0, len input / 4, cum_cost);

		for(;;) {
			t0 := sys->millisec();
			prompt := build_legacy_prompt(sys_prompt, history);
			outpath := sys->sprint("/n/llm/%s/data", llmconn);
			send_reset();
			if(write_full(outpath, prompt) != nil) {
				logf(sys->sprint("Error writing to %s: %r\n", outpath));
				break;
			}
			(tool_called, asst_msg, tool_res) := pump_legacy(ctxt, outpath);
			dt := sys->millisec() - t0;
			turn_count++;
			db_log_turn(turn_count, "assistant", asst_msg, "", "", "", dt, len prompt / 4, cum_cost);
			if(len asst_msg > 0)
				history = append_msg(history, ref Message("assistant", asst_msg));
			if(!tool_called) {
				if(quietmode)
					sys->print("%s\n<<<CLAW_END>>>\n", asst_msg);
				break;
			}
			history = append_msg(history, ref Message("user", "\n<tool_result>\n" + tool_res + "\n</tool_result>\n"));
			db_log_turn(turn_count, "tool", tool_res, "", "", "", 0, len tool_res / 4, cum_cost);
		}
	}
}

# --- Single Tool: Inferno shell -----------------------------------------

tool_shell(ctxt: ref Draw->Context, cmd: string, timeout: int): string
{
	tmp := "/tmp/claw_sh_" + string sys->millisec();
	full := "{ " + cmd + " } > " + tmp + " >[2=1]";

	res: string;
	if(timeout <= 0) {
		res = sh->system(ctxt, full);
	} else {
		done := chan[1] of string;
		pidc := chan[1] of int;
		timer := chan[1] of int;
		spawn run_shell(ctxt, full, pidc, done);
		cpid := <-pidc;
		spawn timer_fn(timeout * 1000, timer);
		alt {
		r := <-done =>
			res = r;
		<-timer =>
			killgrp(cpid);
			sys->remove(tmp);
			return sys->sprint("Error: command timed out after %ds", timeout);
		}
	}

	(output, rerr) := read_all(tmp);
	sys->remove(tmp);
	if(rerr != nil || output == nil)
		output = "";

	if(res != nil)
		return "Exit Status: " + res + "\n" + output;
	if(len output == 0)
		return "(no output)";
	return output;
}

run_shell(ctxt: ref Draw->Context, cmd: string, pidc: chan of int, done: chan of string)
{
	pidc <-= sys->pctl(Sys->NEWPGRP, nil);
	done <-= sh->system(ctxt, cmd);
}

killgrp(pid: int)
{
	fd := sys->open(sys->sprint("/prog/%d/ctl", pid), Sys->OWRITE);
	if(fd != nil)
		sys->fprint(fd, "killgrp");
}

timer_fn(ms: int, c: chan of int)
{
	sys->sleep(ms);
	c <-= 1;
}

# --- llmfs Native Protocol Helpers --------------------------------------

native_tools_md(): string
{
	return
		"# shell\n" +
		"Execute an Inferno sh command in the current 9P namespace and return combined stdout and stderr. " +
		"Use single quotes '...' for strings containing '=' or '#'.\n" +
		"```json\n" +
		"{\"type\":\"object\"," +
		"\"properties\":{" +
		"\"command\":{\"type\":\"string\",\"description\":\"Inferno sh command to execute\"}," +
		"\"timeout\":{\"type\":\"integer\",\"description\":\"Optional timeout in seconds; 0 = no timeout\"}" +
		"},\"required\":[\"command\"]}\n" +
		"```\n";
}

setup_native_session(sys_prompt: string): int
{
	base := sys->sprint("/n/llm/%s", llmconn);
	if(write_full(base + "/system", sys_prompt) != nil)
		return 0;
	if(write_full(base + "/tools", native_tools_md()) != nil)
		return 0;
	return 1;
}

# Match llmfs.b newturn(): smallest non-negative integer not present in messages/.
next_free_turn(): int
{
	mdir := sys->sprint("/n/llm/%s/messages", llmconn);
	fd := sys->open(mdir, Sys->OREAD);
	if(fd == nil)
		return 0;
	used := array[64] of { * => 0 };
	for(;;) {
		(n, a) := sys->dirread(fd);
		if(n <= 0)
			break;
		for(i := 0; i < len a; i++) {
			nm := a[i].name;
			if(nm == "clone")
				continue;
			idx := int nm;
			if(idx >= 0 && string idx == nm) {
				if(idx >= len used) {
					nu := array[idx + 64] of { * => 0 };
					nu[0:] = used;
					used = nu;
				}
				used[idx] = 1;
			}
		}
	}
	for(i := 0; i < len used; i++)
		if(!used[i])
			return i;
	return len used;
}

alloc_turn(): int
{
	cfd := sys->open(sys->sprint("/n/llm/%s/messages/clone", llmconn), Sys->OREAD);
	if(cfd == nil)
		return -1;
	buf := array[16] of byte;
	n := sys->read(cfd, buf, len buf);
	if(n <= 0)
		return -1;
	return int trimws(string buf[0:n]);
}

write_field(turn: int, field, value: string): int
{
	return write_full(sys->sprint("/n/llm/%s/messages/%d/%s", llmconn, turn, field), value) == nil;
}

read_field(turn: int, field: string): string
{
	(s, nil) := read_all(sys->sprint("/n/llm/%s/messages/%d/%s", llmconn, turn, field));
	if(s == nil)
		return "";
	return s;
}

send_reset()
{
	cfd := sys->open(sys->sprint("/n/llm/%s/ctl", llmconn), Sys->OWRITE);
	if(cfd != nil)
		sys->fprint(cfd, "reset");
}

write_full(path: string, text: string): string
{
	fd := sys->open(path, Sys->OWRITE);
	if(fd == nil)
		return sys->sprint("open %s: %r", path);
	buf := array of byte text;
	off := 0;
	while(off < len buf) {
		chunk := len buf - off;
		if(chunk > 4096)
			chunk = 4096;
		n := sys->write(fd, buf[off:off+chunk], chunk);
		if(n <= 0)
			return sys->sprint("write %s: %r", path);
		off += n;
	}
	return nil;
}

read_all(path: string): (string, string)
{
	fd := sys->open(path, Sys->OREAD);
	if(fd == nil)
		return (nil, sys->sprint("open %s: %r", path));
	out := "";
	chunk := array[8192] of byte;
	for(;;) {
		n := sys->read(fd, chunk, len chunk);
		if(n < 0)
			return (nil, sys->sprint("read %s: %r", path));
		if(n == 0)
			break;
		out += string chunk[0:n];
	}
	return (out, nil);
}

parse_tool_calls(s: string): (list of ref ToolCall, string)
{
	if(s == "")
		return (nil, "empty tool_calls");
	rb := bufio->aopen(array of byte s);
	if(rb == nil)
		return (nil, "bufio aopen failed");
	(jv, jerr) := json->readjson(rb);
	if(jerr != nil)
		return (nil, jerr);
	if(jv == nil || !jv.isarray())
		return (nil, "tool_calls not an array");
	out: list of ref ToolCall;
	pick av := jv {
	Array =>
		for(i := 0; i < len av.a; i++) {
			el := av.a[i];
			if(el == nil)
				continue;
			id := get_string_arg(el, "id");
			fn_obj := el.get("function");
			if(fn_obj == nil)
				continue;
			name := get_string_arg(fn_obj, "name");
			args_text := get_string_arg(fn_obj, "arguments");
			args: ref JValue;
			if(args_text != nil && args_text != "") {
				ab := bufio->aopen(array of byte args_text);
				if(ab != nil) {
					(av2, aerr) := json->readjson(ab);
					if(aerr == nil)
						args = av2;
				}
			}
			if(args == nil)
				args = json->jvobject(nil);
			out = ref ToolCall(id, name, args) :: out;
		}
	}
	rev: list of ref ToolCall;
	for(; out != nil; out = tl out)
		rev = hd out :: rev;
	return (rev, nil);
}

get_string_arg(args: ref JValue, name: string): string
{
	if(args == nil)
		return nil;
	v := args.get(name);
	if(v != nil && v.isstring()) {
		pick sval := v {
		String =>	return sval.s;
		}
	}
	return nil;
}

get_int_arg(args: ref JValue, name: string, dflt: int): int
{
	if(args == nil)
		return dflt;
	v := args.get(name);
	if(v == nil)
		return dflt;
	if(v.isint()) {
		pick iv := v {
		Int =>	return int iv.value;
		}
	}
	if(v.isstring()) {
		pick sv := v {
		String =>
			(i, rest) := str->toint(sv.s, 10);
			if(len rest < len sv.s)
				return i;
		}
	}
	return dflt;
}

# --- Legacy data-only fallback ------------------------------------------

append_msg(l: list of ref Message, m: ref Message): list of ref Message
{
	if(l == nil)
		return m :: nil;
	return hd l :: append_msg(tl l, m);
}

build_legacy_prompt(sys_prompt: string, history: list of ref Message): string
{
	p := "<start_of_turn>user\n" + sys_prompt + "\n";
	in_user := 1;
	for(q := history; q != nil; q = tl q) {
		m := hd q;
		if(m.role == "user") {
			if(!in_user) {
				p += "<start_of_turn>user\n";
				in_user = 1;
			}
			p += m.content + "\n";
		} else {
			if(in_user) {
				p += "<end_of_turn>\n";
				in_user = 0;
			}
			p += "<start_of_turn>model\n" + m.content + "<end_of_turn>\n";
		}
	}
	if(in_user)
		p += "<end_of_turn>\n";
	return p + "<start_of_turn>model\n";
}

pump_legacy(ctxt: ref Draw->Context, outpath: string): (int, string, string)
{
	(full_msg, err) := read_all(outpath);
	if(err != nil || full_msg == nil)
		return (0, "", "");
	(before, tail) := str->splitstrl(full_msg, "```json");
	if(tail != nil && len tail > 7) {
		rest := tail[7:];
		(jbody, endt) := str->splitstrl(rest, "```");
		if(endt != nil && len endt >= 3) {
			b := bufio->aopen(array of byte jbody);
			(jv, jerr) := json->readjson(b);
			if(jerr == nil && jv != nil) {
				args := jv.get("arguments");
				cmd := get_string_arg(args, "command");
				timeout := get_int_arg(args, "timeout", 0);
				if(cmd != nil)
					return (1, full_msg, tool_shell(ctxt, cmd, timeout));
			}
		}
	}
	if(!quietmode)
		sys->print("%s\n", before);
	return (0, full_msg, "");
}
