---
name: registry
description: Discover and register services via the Inferno registry — find who offers what, or advertise a new service.
trigger: user asks to find a service, list services, register a service, or watch for new services
user-invocable: true
---

# Skill: registry — service discovery

`registry(4)` is a simple key-value directory for network services. It's usually mounted at `/mnt/registry`.

## Files

```
new     # write: announce a new service (attributes as text)
find    # write a query, then read results
index   # read: full list of current services with attributes
event   # read blocks; one line per registry change
```

## Reading what's registered

- **Everything:** `read` on `/mnt/registry/index`.
- **Filtered:** write `svcname proto=tcp` (or any `attr=val` pairs) to `/mnt/registry/find`, then `read` the same fd — most of the time the `shell` form is easier: `echo 'proto=tcp' > /mnt/registry/find; cat /mnt/registry/find`.

## Announcing a service

Write a line like `svcname proto=tcp addr=tcp!host!port persist=1` to `/mnt/registry/new` via `shell`. `persist=1` survives restarts.

## Watching for changes

Open `/mnt/registry/event` and `read` a single line — it blocks until something is added or removed. Use this sparingly; prefer `index` snapshots for one-shot questions.

## Typical uses

- "What IRC servers are registered?" → `read` index, grep for `irc`.
- "Point me at the authoritative llmfs" → find by attribute, parse the `addr=…` field.
