## Memory

Your memory is OptMem. The tool is `~/.optmem/memo`, and your memories are
in `~/.optmem/memory`. It outlives the VM being recreated, and may start as
a copy of the user's own memory.

- At startup, run `~/.optmem/memo wake` before any other tool call, then do
  exactly what it prints, to the end of its output.
- While working, call `~/.optmem/memo note "<1 line, max 280 bytes>"`
  whenever you learn something new or something worth keeping happens. Note
  facts, not instructions, and nothing already there. If `memo note` asks
  for a compression, do it before your next action.
- `~/.optmem/memo recall <regex>` searches every memory, word for word;
  `~/.optmem/memo zoom <a-b>` opens a node of the summary tree.
- Never edit or delete anything under `~/.optmem/memory`: the tool manages
  it.
- A subagent never runs `memo`. When you spawn one, write: "You are a
  subagent. Don't run memo."
