implement Agent;

include "sys.m";
sys: Sys;
include "draw.m";
draw: Draw;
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

Agent: module
{
	init: fn(ctxt: ref Draw->Context, argv: list of string);
};

Message: adt
{
	role: string;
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
max_context: int = 1024*64;
skills: list of ref Skill = nil;
quietmode: int = 0;
use_native_tools: int = 0;
last_turn: int = -1;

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


	if(argv != nil)
		argv = tl argv;
	while(argv != nil && len hd argv > 1 && (hd argv)[0] == '-') {
		opt := hd argv;
		argv = tl argv;
		if(opt == "-q")
			quietmode = 1;
	}
	if(argv != nil) {
		llmconn = hd argv;
	}
	else {
		cfd := sys->open("/n/llm/clone", Sys->OREAD);
		if(cfd == nil) {
			logf(sys->sprint("Error: Could not open /n/llm/clone: %r\n"));
			return;
		}
		buf := array[32] of byte;
		n := sys->read(cfd, buf, len buf);
		if(n > 0)
			llmconn = string buf[0:n];
		else {
			logf("Error reading /n/llm/clone\n");
			return;
		}
		logf("Acquired active session connection from clone.\n");
	}

	logf(sys->sprint("Starting Agent loop on connection /n/llm/%s\n", llmconn));

	fetch_info();
	load_skills();

	use_native_tools = (sys->stat(sys->sprint("/n/llm/%s/tools", llmconn)).t0 >= 0 &&
		sys->stat(sys->sprint("/n/llm/%s/messages", llmconn)).t0 >= 0);

	sys_prompt := build_system_prompt();
	if(quietmode) {
		if(use_native_tools)
			sys_prompt += "\n\n## Voice Output Mode\nYou are responding via a voice interface. Use your tools to inspect or control anything in the Inferno namespace (/mnt/registry, /n/worktop, /n/audio, /n/camera, /n/tts, /n/stt, etc.) before answering. When all tool calls are done, output your final spoken reply as 1 to 3 concise plain spoken sentences without markdown, asterisks, or bullet points.\n";
		else
			sys_prompt += "\n\n## Voice Output Mode\nYou are responding via a voice interface. Whenever the user asks to inspect or control anything in the Inferno namespace (/mnt/registry, /n/worktop, /n/audio, /n/camera, /n/tts, /n/stt, etc.), IMMEDIATELY invoke tools using ```json blocks first (never just announce that you will check or do something without a tool call). Only AFTER all tool calls finish, output your final spoken reply as 1 to 3 concise plain spoken sentences without markdown, asterisks, or bullet points.\n";
	}
	if(use_native_tools) {
		send_reset();
		if(!setup_native_session(sys_prompt)) {
			logf("Warning: failed to set up native llmfs tools session; falling back to data mode.\n");
			use_native_tools = 0;
		}
	}
	agent_loop(ctxt, sys_prompt);
}

fetch_info()
{
	fd := sys->open("/n/llm/info", Sys->OREAD);
	if(fd == nil)
		return;

	buf := array[1024] of byte;
	n := sys->read(fd, buf, len buf);
	if(n > 0) {
		content := string buf[0:n];
		(num_lines, lines) := sys->tokenize(content, "\n");
		while(lines != nil) {
			line := hd lines;
			if(len line > 15 && line[0:15] == "context_length:") {
				val := line[15:];
				while(len val > 0 && (val[0] == ' ' || val[0] == '\t'))
					val = val[1:];
				max_context = int val;
				logf(sys->sprint("Loaded context length: %d\n", max_context));
				break;
			}
			lines = tl lines;
		}
	}
}

build_system_prompt(): string
{
	logf("Reading SOUL.md...\n");
	soul := read_clawfile("SOUL.md");
	if(soul == nil || len soul == 0)
		soul = "You are Claw, a Limbo-native agent running on Inferno OS. You think in namespaces and 9P: most services you use — IRC, auth, registry, other LLMs — appear as fileservers mounted somewhere in /n or /mnt. Prefer reading, writing, and cat'ing files over bespoke protocols.";

	logf("Reading tools.md...\n");
	tools_doc := read_clawfile("tools.md");
	if(tools_doc == nil || len tools_doc == 0) {
		tools_doc = "## Tools\n\n" +
			"- **read**(path, offset?, limit?) — read lines from a file\n" +
			"- **write**(path, content) — overwrite a file (creates dirs as needed)\n" +
			"- **edit**(path, oldText, newText) — single-occurrence replacement\n" +
			"- **multi_edit**(path, edits: [{oldText,newText}]) — batch replacements\n" +
			"- **shell**(command, timeout?) — run an Inferno sh command; stdout+stderr captured\n" +
			"- **ls**(path) — list a directory (or stat a file)\n" +
			"- **glob**(dir, pattern) — recursive filename match under dir\n" +
			"- **grep**(pattern, path) — grep -n <pattern> <path>\n" +
			"- **skill**(name, args?) — load a skill's instructions into your context for on-demand guidance\n";
	}

	idx := "";
	if(skills != nil) {
		idx = "\n## Available skills\n\n" +
			"Skills are scoped capability guides. When the user's request matches a skill's description, invoke `skill` with its name to receive the skill's full instructions, then act on them.\n\n";
		ss := skills;
		while(ss != nil) {
			sk := hd ss;
			idx += sys->sprint("- **%s** — %s", sk.name, sk.description);
			if(len sk.trigger > 0)
				idx += sys->sprint(" _(trigger: %s)_", sk.trigger);
			idx += "\n";
			ss = tl ss;
		}
	}

	if(use_native_tools)
		return soul + "\n\n" + idx;

	proto := "\n\n## Tool-call protocol\n\n" +
		"To invoke a tool, output a raw JSON block wrapped in exactly ```json and ```:\n" +
		"```json\n{\"name\": \"shell\", \"arguments\": {\"command\": \"ls /n\"}}\n```\n" +
		"Only one tool call per turn. Do NOT merely narrate what you plan to do — if a tool is needed, emit the ```json block immediately. After the tool result arrives as a `<tool_result>` message, continue the task.\n";

	return soul + "\n\n" + tools_doc + idx + proto;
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
		if(fd == nil) {
			logf("No skills directory at /lib/claw/skills or ./skills.\n");
			return;
		}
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
	while(paths != nil) {
		sk := load_skill_file(hd paths);
		if(sk != nil) {
			skills = sk :: skills;
			if(count > 0)
				names += ", ";
			names += sk.name;
			count++;
		}
		paths = tl paths;
	}

	if(count == 0)
		logf(sys->sprint("Skills directory %s is empty.\n", dir));
	else
		logf(sys->sprint("Loaded %d skills from %s: %s\n", count, dir, names));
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
	bl := len base;
	if(bl > 3 && base[bl-3:] == ".md")
		base = base[0:bl-3];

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
			while(lines != nil) {
				line := hd lines;
				(k, vr) := str->splitstrl(line, ":");
				if(vr != nil && len vr > 0) {
					v := vr[1:];
					while(len v > 0 && (v[0] == ' ' || v[0] == '\t'))
						v = v[1:];
					while(len v > 0 && (v[len v - 1] == ' ' || v[len v - 1] == '\t' || v[len v - 1] == '\r'))
						v = v[0:len v - 1];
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
				lines = tl lines;
			}
		}
	}

	return ref Skill(name, description, trigger, userinvocable, body, path);
}

find_skill(name: string): ref Skill
{
	ss := skills;
	while(ss != nil) {
		sk := hd ss;
		if(sk.name == name)
			return sk;
		ss = tl ss;
	}
	return nil;
}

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

		if(len input > 0 && input[0] == '!') {
			cmd := input[1:];
			err := sh->system(ctxt, cmd);
			if(err != nil)
				sys->print("! %s\n", err);
			continue;
		}

		if(len input > 0 && input[0] == '/') {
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
				sys->print("No invocable skill '%s'. Available: ", sname);
				ss := skills;
				first := 1;
				while(ss != nil) {
					s2 := hd ss;
					if(s2.userinvocable) {
						if(!first)
							sys->print(", ");
						sys->print("%s", s2.name);
						first = 0;
					}
					ss = tl ss;
				}
				if(first)
					sys->print("(none)");
				sys->print("\n");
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
			last_turn = ut;
			log_transcript("user: " + input);

			for(;;) {
				logf("[Trace] Sending native llmfs request...\n");
				err := write_full(sys->sprint("/n/llm/%s/ctl", llmconn), "send");
				if(err != nil) {
					logf(sys->sprint("Error: ctl send failed: %s\n", err));
					break;
				}
				asst := last_turn + 1;
				finish := read_field(asst, "finish_reason");
				content := read_field(asst, "content");
				last_turn = asst;
				log_transcript("assistant: " + content);

				if(finish == "tool_calls") {
					tc_text := read_field(asst, "tool_calls");
					(calls, perr) := parse_tool_calls(tc_text);
					if(perr != nil) {
						logf(sys->sprint("[tool_calls parse error: %s]\n", perr));
						break;
					}
					for(cl := calls; cl != nil; cl = tl cl) {
						call := hd cl;
						logf(sys->sprint("[tool] %s\n", call.name));
						res := dispatch_tool(ctxt, call.name, call.args);
						logf(sys->sprint("Result:\n%s\n", res));
						tt := alloc_turn();
						if(tt < 0) {
							logf("Error: could not allocate tool turn\n");
							break;
						}
						write_field(tt, "role", "tool");
						write_field(tt, "tool_call_id", call.id);
						write_field(tt, "content", res);
						last_turn = tt;
					}
					continue;
				}

				if(quietmode)
					sys->print("%s\n<<<CLAW_END>>>\n", content);
				else
					sys->print("%s\n", content);
				break;
			}
			continue;
		}

		history = append_msg(history, ref Message("user", input));

		for(;;) {
			logf("[Trace] Enforcing context limit...\n");
			history = enforce_context_limit(sys_prompt, history);

			outpath := sys->sprint("/n/llm/%s/data", llmconn);

			logf("[Trace] Sending reset to ctl...\n");
			send_reset();

			logf("[Trace] Building prompt...\n");
			prompt := build_prompt(sys_prompt, history);
			logf("[Trace] Opening data file for writing...\n");
			fd := sys->open(outpath, Sys->OWRITE);
			if(fd != nil) {
				logf("[Trace] Writing prompt to data via bufio...\n");
				bfd := bufio->fopen(fd, Sys->OWRITE);
				if(bfd != nil) {
					bfd.puts(prompt);
					bfd.flush();
					bfd.close();
				}
				fd = nil;
				logf("[Trace] Logging transcript...\n");
				log_transcript(prompt);
			}
			else {
				logf(sys->sprint("Error writing to data file: %r\n"));
				break;
			}

			logf("[Trace] Pumping assistant...\n");
			(tool_called, asst_msg, tool_res) := pump_assistant(ctxt, outpath);
			logf(sys->sprint("[Trace] Pump completed. tool_called: %d\n", tool_called));
			
			if(len asst_msg > 0)
				history = append_msg(history, ref Message("assistant", asst_msg));

			if(!tool_called) {
				if(quietmode)
					sys->print("%s\n<<<CLAW_END>>>\n", asst_msg);
				break;
			}

			logf("[Trace] Appending tool result to user history...\n");
			history = append_msg(history, ref Message("user", "\n<tool_result>\n" + tool_res + "\n</tool_result>\n"));
		}
	}
}

pump_assistant(ctxt: ref Draw->Context, outpath: string): (int, string, string)
{
	afd := bufio->fopen(sys->open(outpath, Sys->OREAD), Sys->OREAD);
	if(afd == nil) {
		logf(sys->sprint("Error: Could not open assistant output file %s: %r\n", outpath));
		return (0, "", "");
	}

	capture_mode := 0;
	json_buf := "";
	full_msg := "";

	for(;;) {
		buf := array[1] of byte;
		n := afd.read(buf, 1);
		if(n <= 0)
			break;

		charstr := string buf[0:1];
		full_msg += charstr;

		if(capture_mode) {
			json_buf += charstr;

			# Check for ending ``` (or </tool_call> as a fallback)
			if(len json_buf >= 3 && json_buf[len json_buf - 3:] == "```") {
				capture_mode = 0;
				json_body := json_buf[0:len json_buf - 3];
				afd.close();
				afd = nil;
				res := execute_tool(ctxt, json_body);
				return (1, full_msg, res);
			}
			else if(len json_buf >= 12 && json_buf[len json_buf - 12:] == "</tool_call>") {
				capture_mode = 0;
				json_body := json_buf[0:len json_buf - 12];
				afd.close();
				afd = nil;
				res := execute_tool(ctxt, json_body);
				return (1, full_msg, res);
			}
		}
		else {
			json_buf += charstr;
			if(len json_buf > 15)
				json_buf = json_buf[1:];

			if(len json_buf >= 7 && json_buf[len json_buf - 7:] == "```json") {
				capture_mode = 1;
				json_buf = "";
			}
			else if(len json_buf >= 11 && json_buf[len json_buf - 11:] == "<tool_call>") {
				capture_mode = 1;
				json_buf = "";
			}
			else if(len json_buf >= 12 && json_buf[len json_buf - 12:] == "```tool_call") {
				capture_mode = 1;
				json_buf = "";
			}

			if(!capture_mode && !quietmode) {
				sys->print("%s", charstr);
			}
		}
	}
	afd.close();
	afd = nil;
	return (0, full_msg, "");
}

execute_tool(ctxt: ref Draw->Context, tool_json: string): string
{
	logf("\n[Executing tool call]\n");
	b := bufio->aopen(array of byte tool_json);
	if(b == nil) {
		return "Failed to open JSON buffer";
	}

	(jv, err) := json->readjson(b);
	if(jv == nil) {
		return sys->sprint("JSON parsing failed: %s", err);
	}

	name_val := jv.get("name");
	if(name_val == nil ||!name_val.isstring()) {
		return "Tool call missing valid 'name' field";
	}
	name := "";
	pick v := name_val {
	String =>
		name = v.s;
	}

	args_val := jv.get("arguments");
	if(args_val == nil ||!args_val.isobject()) {
		return "Tool call missing 'arguments' object";
	}

	result := dispatch_tool(ctxt, name, args_val);
	logf(sys->sprint("Result:\n%s\n", result));
	return result;
}

dispatch_tool(ctxt: ref Draw->Context, name: string, args_val: ref JValue): string
{
	result := "";

	case name {
	"read" =>
		path := get_string_arg(args_val, "path");
		offset := get_int_arg(args_val, "offset", 1);
		limit := get_int_arg(args_val, "limit", 2000);
		if(path == nil)
			result = "Error: missing 'path' argument";
		else
			result = tool_read(path, offset, limit);
	"write" =>
		path := get_string_arg(args_val, "path");
		content := get_string_arg(args_val, "content");
		if(path == nil || content == nil)
			result = "Error: missing 'path' or 'content' argument";
		else
			result = tool_write(path, content);
	"edit" =>
		path := get_string_arg(args_val, "path");
		oldText := get_string_arg(args_val, "oldText");
		newText := get_string_arg(args_val, "newText");
		if(path == nil || oldText == nil || newText == nil)
			result = "Error: missing 'path', 'oldText', or 'newText' argument";
		else
			result = tool_edit(path, oldText, newText);
	"multi_edit" =>
		path := get_string_arg(args_val, "path");
		edits := args_val.get("edits");
		if(path == nil || edits == nil)
			result = "Error: missing 'path' or 'edits' argument";
		else
			result = tool_multi_edit(path, edits);
	"shell" =>
		cmd := get_string_arg(args_val, "command");
		timeout := get_int_arg(args_val, "timeout", 0);
		if(cmd == nil)
			result = "Error: missing 'command' argument";
		else
			result = tool_shell(ctxt, cmd, timeout);
	"ls" =>
		path := get_string_arg(args_val, "path");
		if(path == nil)
			result = "Error: missing 'path' argument";
		else
			result = tool_ls(path);
	"glob" =>
		dir := get_string_arg(args_val, "dir");
		pattern := get_string_arg(args_val, "pattern");
		if(dir == nil || pattern == nil)
			result = "Error: missing 'dir' or 'pattern' argument";
		else
			result = tool_glob(dir, pattern);
	"grep" =>
		pattern := get_string_arg(args_val, "pattern");
		path := get_string_arg(args_val, "path");
		if(pattern == nil || path == nil)
			result = "Error: missing 'pattern' or 'path' argument";
		else
			result = tool_grep(ctxt, pattern, path);
	"skill" =>
		sname := get_string_arg(args_val, "name");
		sargs := get_string_arg(args_val, "args");
		if(sname == nil)
			result = "Error: missing 'name' argument";
		else {
			sk := find_skill(sname);
			if(sk == nil)
				result = sys->sprint("Error: no skill named '%s'", sname);
			else {
				result = "[skill: " + sk.name + "]\n" + sk.body;
				if(sargs != nil && len sargs > 0)
					result += "\n\nArgs: " + sargs;
			}
		}
	* =>
		result = sys->sprint("Error: Unknown tool '%s'", name);
	}

	return result;
}

get_string_arg(args: ref JValue, name: string): string
{
	v := args.get(name);
	if(v != nil && v.isstring()) {
		pick sval := v {
		String =>
			return sval.s;
		}
	}
	return nil;
}

get_int_arg(args: ref JValue, name: string, dflt: int): int
{
	v := args.get(name);
	if(v == nil)
		return dflt;
	if(v.isint()) {
		pick iv := v {
		Int =>
			return int iv.value;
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

read_all(path: string): (string, string)
{
	fd := sys->open(path, Sys->OREAD);
	if(fd == nil)
		return (nil, sys->sprint("Could not open %s: %r", path));
	out := "";
	chunk := array[8192] of byte;
	for(;;) {
		n := sys->read(fd, chunk, len chunk);
		if(n < 0)
			return (nil, sys->sprint("read error: %r"));
		if(n == 0)
			break;
		out += string chunk[0:n];
	}
	return (out, nil);
}

tool_read(path: string, offset: int, limit: int): string
{
	bfd := bufio->open(path, Sys->OREAD);
	if(bfd == nil)
		return sys->sprint("Error: Could not open file %s: %r", path);

	if(offset < 1)
		offset = 1;
	if(limit <= 0)
		limit = 2000;

	out := "";
	lineno := 0;
	emitted := 0;
	for(;;) {
		line := bfd.gets('\n');
		if(line == nil)
			break;
		lineno++;
		if(lineno < offset)
			continue;
		out += line;
		emitted++;
		if(emitted >= limit)
			break;
	}
	bfd.close();

	if(lineno == 0)
		return "File is empty.";
	if(emitted == 0)
		return sys->sprint("No lines in range: file has %d lines, offset=%d.", lineno, offset);
	return out;
}

tool_write(path: string, content: string): string
{
	fd := sys->open(path, Sys->OWRITE | Sys->OTRUNC);
	if(fd == nil)
		fd = sys->open(path, Sys->OWRITE);
	if(fd == nil) {
		mkdirs(path);
		fd = sys->create(path, Sys->OWRITE, 8r666);
	}
	if(fd == nil)
		return sys->sprint("Error: Could not open or create file %s: %r", path);

	buf := array of byte content;
	n := sys->write(fd, buf, len buf);
	if(n < 0)
		return sys->sprint("Error writing to file: %r");

	return "File written successfully.";
}

tool_edit(path: string, oldText: string, newText: string): string
{
	(content, err) := read_all(path);
	if(err != nil)
		return "Error: " + err;

	(a, b) := str->splitstrl(content, oldText);
	if(b == nil || len b == 0)
		return "Error: oldText not found in file.";

	after := b[len oldText:];
	(nil, b2) := str->splitstrl(after, oldText);
	if(b2 != nil && len b2 > 0)
		return sys->sprint("Error: oldText matches more than once in %s; provide more surrounding context to make it unique.", path);

	new_content := a + newText + after;

	return tool_write(path, new_content);
}

tool_multi_edit(path: string, edits: ref JValue): string
{
	if(edits == nil || !edits.isarray())
		return "Error: 'edits' must be a JSON array of {oldText, newText} objects";

	arr: array of ref JValue;
	pick ev := edits {
	Array =>
		arr = ev.a;
	}

	(content, err) := read_all(path);
	if(err != nil)
		return "Error: " + err;

	for(i := 0; i < len arr; i++) {
		e := arr[i];
		if(e == nil || !e.isobject())
			return sys->sprint("Error: edit %d is not an object", i);
		oldText := get_string_arg(e, "oldText");
		newText := get_string_arg(e, "newText");
		if(oldText == nil || newText == nil)
			return sys->sprint("Error: edit %d missing oldText or newText", i);

		(a, b) := str->splitstrl(content, oldText);
		if(b == nil || len b == 0)
			return sys->sprint("Error: edit %d oldText not found", i);
		after := b[len oldText:];
		(nil, b2) := str->splitstrl(after, oldText);
		if(b2 != nil && len b2 > 0)
			return sys->sprint("Error: edit %d oldText matches more than once; provide more context", i);
		content = a + newText + after;
	}

	return tool_write(path, content);
}

tool_shell(ctxt: ref Draw->Context, cmd: string, timeout: int): string
{
	logf(sys->sprint("Running shell command: %s\n", cmd));

	tmp := "/tmp/sh_out_" + string sys->millisec();
	full := "{ " + cmd + " } > " + tmp + " >[2=1]";

	res: string;
	if(timeout <= 0) {
		res = sh->system(ctxt, full);
	}
	else {
		done := chan[1] of string;
		timer := chan[1] of int;
		spawn run_shell(ctxt, full, done);
		spawn timer_fn(timeout * 1000, timer);
		alt {
			r := <-done =>
				res = r;
			<-timer =>
				sys->remove(tmp);
				return sys->sprint("Error: command timed out after %ds", timeout);
		}
	}

	(output, rerr) := read_all(tmp);
	sys->remove(tmp);
	if(rerr != nil)
		output = "";

	if(res != nil)
		return "Exit Status: " + res + "\n" + output;

	if(len output == 0)
		return "Command executed with no output.";
	return output;
}

run_shell(ctxt: ref Draw->Context, cmd: string, done: chan of string)
{
	r := sh->system(ctxt, cmd);
	done <-= r;
}

timer_fn(ms: int, c: chan of int)
{
	sys->sleep(ms);
	c <-= 1;
}

tool_ls(path: string): string
{
	(ok, d) := sys->stat(path);
	if(ok < 0)
		return sys->sprint("Error: stat %s: %r", path);
	if((d.mode & Sys->DMDIR) == 0)
		return fmt_dir_entry(d) + "\n";

	fd := sys->open(path, Sys->OREAD);
	if(fd == nil)
		return sys->sprint("Error: open %s: %r", path);

	out := "";
	for(;;) {
		(n, a) := sys->dirread(fd);
		if(n <= 0)
			break;
		for(i := 0; i < len a; i++)
			out += fmt_dir_entry(a[i]) + "\n";
	}
	if(out == "")
		return "Directory is empty.\n";
	return out;
}

fmt_dir_entry(d: Sys->Dir): string
{
	kind := "-";
	if((d.mode & Sys->DMDIR) != 0)
		kind = "d";
	return sys->sprint("%s %8bd %s", kind, d.length, d.name);
}

tool_glob(dir: string, pattern: string): string
{
	matches := glob_walk(dir, pattern, nil);
	if(matches == nil)
		return "No matches.\n";
	out := "";
	count := 0;
	truncated := 0;
	while(matches != nil) {
		if(count >= 500) {
			truncated = 1;
			break;
		}
		out += hd matches + "\n";
		matches = tl matches;
		count++;
	}
	if(truncated)
		out += "... (truncated at 500 results)\n";
	return out;
}

glob_walk(dir: string, pattern: string, acc: list of string): list of string
{
	fd := sys->open(dir, Sys->OREAD);
	if(fd == nil)
		return acc;
	for(;;) {
		(n, a) := sys->dirread(fd);
		if(n <= 0)
			break;
		for(i := 0; i < len a; i++) {
			name := a[i].name;
			full := dir;
			if(len full > 0 && full[len full - 1] != '/')
				full += "/";
			full += name;
			if((a[i].mode & Sys->DMDIR) != 0)
				acc = glob_walk(full, pattern, acc);
			else if(glob_match(pattern, name))
				acc = full :: acc;
		}
	}
	return acc;
}

glob_match(pat: string, name: string): int
{
	if(pat == "*")
		return 1;
	if(len pat >= 2 && pat[0] == '*') {
		suf := pat[1:];
		if(str->contains(suf, "*"))
			return pat == name;
		if(len name < len suf)
			return 0;
		return name[len name - len suf:] == suf;
	}
	if(len pat >= 2 && pat[len pat - 1] == '*') {
		pre := pat[0:len pat - 1];
		if(len name < len pre)
			return 0;
		return name[0:len pre] == pre;
	}
	return pat == name;
}

tool_grep(ctxt: ref Draw->Context, pattern: string, path: string): string
{
	cmd := "grep -n " + shquote(pattern) + " " + shquote(path);
	return tool_shell(ctxt, cmd, 0);
}

shquote(s: string): string
{
	out := "'";
	for(i := 0; i < len s; i++) {
		if(s[i] == '\'')
			out += "'\\''";
		else
			out += s[i:i+1];
	}
	out += "'";
	return out;
}

mkdirs(path: string): int
{
	(n, parts) := sys->tokenize(path, "/");
	if(n <= 1)
		return 1;

	dir := "";
	if(path != nil && path[0] == '/')
		dir = "/";

	while(parts != nil && tl parts != nil) {
		p := hd parts;
		if(dir == "/")
			dir += p;
		else if(dir != "")
			dir += "/" + p;
		else
			dir = p;

		(opt, d) := sys->stat(dir);
		if(opt < 0) {
			fd := sys->create(dir, Sys->OREAD, Sys->DMDIR | 8r777);
			if(fd == nil)
				return 0;
			fd = nil;
		}
		else if((d.mode & Sys->DMDIR) == 0) {
			return 0;
		}
		parts = tl parts;
	}
	return 1;
}

append_msg(l: list of ref Message, m: ref Message): list of ref Message
{
	if(l == nil)
		return m::nil;
	return hd l::append_msg(tl l, m);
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

setup_native_session(sys_prompt: string): int
{
	base := sys->sprint("/n/llm/%s", llmconn);
	if(write_full(base + "/system", sys_prompt) != nil)
		return 0;
	if(write_full(base + "/tools", native_tools_md()) != nil)
		return 0;
	last_turn = -1;
	return 1;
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
	return int string buf[0:n];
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

native_tools_md(): string
{
	return
		"# read\nRead a text file. Returns lines [offset .. offset+limit-1] (1-indexed).\n```json\n" +
		"{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}\n```\n\n" +
		"# write\nWrite content to a file or Styx control file (e.g. /n/worktop/ctl, /n/tts/text). Creates parent dirs if needed.\n```json\n" +
		"{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}\n```\n\n" +
		"# edit\nReplace unique exact oldText with newText in a file.\n```json\n" +
		"{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"oldText\":{\"type\":\"string\"},\"newText\":{\"type\":\"string\"}},\"required\":[\"path\",\"oldText\",\"newText\"]}\n```\n\n" +
		"# multi_edit\nApply several exact edits to one file atomically.\n```json\n" +
		"{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"edits\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"oldText\":{\"type\":\"string\"},\"newText\":{\"type\":\"string\"}},\"required\":[\"oldText\",\"newText\"]}}},\"required\":[\"path\",\"edits\"]}\n```\n\n" +
		"# shell\nExecute an Inferno sh command and return combined stdout and stderr.\n```json\n" +
		"{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"timeout\":{\"type\":\"integer\"}},\"required\":[\"command\"]}\n```\n\n" +
		"# ls\nList a directory or stat a file.\n```json\n" +
		"{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}\n```\n\n" +
		"# glob\nRecursively find files matching a basename pattern under dir.\n```json\n" +
		"{\"type\":\"object\",\"properties\":{\"dir\":{\"type\":\"string\"},\"pattern\":{\"type\":\"string\"}},\"required\":[\"dir\",\"pattern\"]}\n```\n\n" +
		"# grep\nRegex search via Inferno grep.\n```json\n" +
		"{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\",\"path\"]}\n```\n\n" +
		"# skill\nLoad a named skill's full instructions from /lib/claw/skills.\n```json\n" +
		"{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"args\":{\"type\":\"string\"}},\"required\":[\"name\"]}\n```\n";
}

build_prompt(sys_prompt: string, history: list of ref Message): string
{
	p := "<start_of_turn>user\n" + sys_prompt + "\n";

	in_user := 1;

	q := history;
	while(q != nil) {
		m := hd q;
		role := m.role;
		
		if (role == "user") {
			if (!in_user) {
				p += "<start_of_turn>user\n";
				in_user = 1;
			}
			p += m.content + "\n";
		} else {
			if (in_user) {
				p += "<end_of_turn>\n";
				in_user = 0;
			}
			p += "<start_of_turn>model\n" + m.content + "<end_of_turn>\n";
		}
		q = tl q;
	}
	
	if (in_user) {
		p += "<end_of_turn>\n";
	}

	p += "<start_of_turn>model\n";
	return p;
}

# 1 char roughly 0.3 tokens
enforce_context_limit(sys_prompt: string, history: list of ref Message): list of ref Message
{
	for(;;) {
		total_len := len sys_prompt;

		q := history;
		while(q != nil) {
			m := hd q;
			total_len += len m.role + len m.content + 40;
			# some buffer for formatting
			q = tl q;
		}

		est_tokens := total_len / 3;
		if(est_tokens < max_context || history == nil)
			break;

		# pop oldest history element
		history = tl history;
	}
	return history;
}

log_transcript(prompt: string)
{
	logfd := sys->open("transcript.log", Sys->OWRITE);
	if(logfd == nil)
		logfd = sys->create("transcript.log", Sys->OWRITE, 8r666);
	if(logfd != nil) {
		sys->seek(logfd, big 0, Sys->SEEKEND);
		# We can use the current time if we load Daytime or just a separator
		sys->fprint(logfd, "========== PROMPT ==========\n%s\n============================\n\n", prompt);
	}
}
