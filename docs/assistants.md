# Set up an assistant

An assistant such as Claude Code can read the PDF that is open in Palimpsest, take tables and
texts out of it for you, and suggest changes to it. Each change waits for you.

Setting one up takes a minute, and you do it once.

## The three steps

Open **Settings › Assistants › Set up an assistant › Set up…**,
or press **Set one up** on the start page, or search for *Set up an assistant*. Palimpsest then takes you through it:

1. **Choose your assistant.** Claude Code, Claude Desktop, Codex, Pi, or another
   one that speaks MCP.
2. **Run the command, or add the settings, that Palimpsest shows.** Press **Copy**
   and paste it where the step says. It already has the right path and a key made for this
   assistant.
3. **Say hello.** Start the assistant again if it was running, and ask it:
   *Connect to Palimpsest and tell me which file is open.*

The line at the foot of that window changes to **is connected** when it worked.
From then on the assistant connects by itself whenever Palimpsest is open.

If you close the window without copying anything, nothing is kept.

### What you will see for each assistant

The path and the key here are only examples. Use what Palimpsest shows you.

**Claude Code** — run in a terminal, in any folder:

```
claude mcp add --transport stdio --scope user palimpsest -- "C:\…\Palimpsest\palimpsest.exe" --mcp --key YOUR-KEY
```

`--scope user` makes it work in every folder, not only in the one where you ran it.

**Codex** — run in a terminal:

```
codex mcp add palimpsest -- "C:\…\Palimpsest\palimpsest.exe" --mcp --key YOUR-KEY
```

**Pi** — run in a terminal:

```
pi mcp add palimpsest --exposure direct -- "C:\…\Palimpsest\palimpsest.exe" --mcp --key YOUR-KEY
```

**Claude Desktop** — open **Settings › Developer › Edit Config** and add this to
the file it shows. If the file already has an `"mcpServers"` part, put only the
`"palimpsest"` entry into it. Then quit Claude Desktop completely, also from its icon
beside the clock, and start it again.

```json
{
  "mcpServers": {
    "palimpsest": {
      "command": "C:\\…\\Palimpsest\\palimpsest.exe",
      "args": ["--mcp", "--key", "YOUR-KEY"]
    }
  }
}
```

**Another assistant** — add the same program and arguments where it lists its MCP
servers. It is a stdio server.

On **Linux** and **macOS** the program is the helper that comes with the app
(`palimpsest-mcp` beside it on Linux, `Palimpsest-mcp` inside the app on macOS), with the same
arguments. Palimpsest shows the right path.

## What it can and cannot do

| It can | It cannot |
|---|---|
| Read and search the open file with its comments, and open another | Accept its own suggestions |
| Take tables, texts and pictures out of it for you | Write those to a file by itself |
| Suggest changes to text, pictures, form fields, comments, links and contents | Undo your edits |
| Take back its own waiting suggestions | Save over your file |
| Save a copy beside the file | Put a signature on a page, or see your bookmarks |

**Its suggestions** wait under the page. Press **Go through them**: each is shown at its place, and
**Accept** or **Dismiss** goes on to the next. They are listed under **Changes** in the sidebar too,
and nothing in the file changes before you accept one.

**What it takes out** opens beside the pages and is listed under **Extracted** in the sidebar. A
press on the page number at the end of a row shows where the figure stands. A warning there means
that its words were not found on that page, so check that row first. Copy it, or save it as a CSV,
Markdown or picture file. It is kept only while the file is open.

 It sees pages as pictures only while **Share pictures of pages** is on in
**Settings › Assistants**; it can read the text either way. What an assistant reads may leave
this computer through the company that runs it.

## Good first requests

- *Proofread pages 1 to 5 and suggest corrections.*
- *Find every place that says 2025 and suggest 2026.*
- *Fill in this form with what I tell you.*
- *Give me every amount in this contract with its date, as a table.*
- *Highlight what I need for the method section, and say why.*
- *Make a table of contents from the headings.*
- In Claude Code, type `/` and look for `palimpsest`: `proofread`, `extract`, `annotate`,
  `make-contents` and `fill-form` are ready-made requests.

## Without a key

An assistant that has no key can still ask. Palimpsest asks you in the window, and you
allow it or decline it.

## If it does not connect

- **Is Palimpsest open?** The assistant reaches the open window; it does not start
  Palimpsest.
- **Does the assistant know about it?** In Claude Code and Codex, type `/mcp`:
  `palimpsest` should be in the list. `claude mcp list` says the same in a terminal. If it
  is not there, start the assistant again, then look again.
- **It says that `palimpsest` already exists.** An older entry is in the way. Remove it, then
  run the command from Palimpsest again:

  ```
  claude mcp remove palimpsest --scope user
  codex mcp remove palimpsest
  ```
- **It works in one folder only.** Up to version 0.2.0 the command that Palimpsest showed had no
  `--scope user`, so Claude Code knew it only in the folder where it was run. In that
  folder, run `claude mcp remove palimpsest --scope local`, then set it up again.
- **It says that another assistant is connected.** One is connected at a time. Press
  **Disconnect** in **Settings › Assistants**, then ask the assistant to connect again.
- **You declined it.** It does not ask again. Set it up as above, or restart the assistant so that it can ask anew.
- **You moved Palimpsest to another folder.** The command holds the old path. Remove the entry
  and set the assistant up again.
- **Claude Desktop shows nothing.** Its logs are in `%APPDATA%\Claude\logs` on Windows.
  A missing comma in the settings file is the usual reason.
- **Several Palimpsest windows are open.** The assistant gets the list and asks you which one,
  or you name it: *connect to the Palimpsest window with report.pdf*

## Take it back

Press **Forget** beside the assistant in **Settings › Assistants**. Its key stops working at once.
To clear it from the assistant as well, use the remove command above.

The key lets a program on this computer into Palimpsest without asking, so treat it like a
password: do not post it or put it in a shared file. Palimpsest keeps only a fingerprint of it
and cannot show it again. If you lost it, forget the assistant and set it up again.

## How it is connected

The assistant starts Palimpsest's helper, which has no window (`palimpsest.exe --mcp` on
Windows, `palimpsest-mcp` elsewhere). It passes each request to the open window through a named
pipe on Windows and a socket in your own runtime folder elsewhere. Only your own account can
use it, and nothing listens on the network.
