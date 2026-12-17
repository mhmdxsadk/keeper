<img src="assets/keeper-avatar.png" alt="Keeper avatar" width="140">

# Keeper

Keeper is a Telegram front end for [Latch](https://github.com/mhmdxsadk/latch),
which gives AI agents a limited API for monitoring and managing a Linux server.
Keeper shows the changes an agent asks for in a private Telegram chat, lets you
approve or deny them with a tap, and can carry the chat with the agent itself.

Keeper is one example of what can sit on Latch's admin socket. It uses Latch's
public [`api`](https://pkg.go.dev/github.com/mhmdxsadk/latch/api) package, the
same one a phone app or a script would use. Latch works with any agent and
needs nothing from Keeper.

Keeper is pre-release software. It runs as root, because Latch's admin socket
only accepts root; each agent turn runs as the agent's own account.

## Requirements

- [Latch](https://github.com/mhmdxsadk/latch) installed and running.
- Linux with systemd.
- A Telegram bot from [@BotFather](https://t.me/BotFather).
- For the chat: [Docker Agent](https://github.com/docker/cagent) under its own
  Linux account.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/mhmdxsadk/keeper/main/scripts/install.sh | sudo sh
```

The installer checks the download's SHA-256 checksum, and its cosign
signature when cosign is installed. It installs `/usr/local/bin/keeper`, the
`keeper` service and an example config at `/etc/keeper/config.example.yaml`. It
never writes your config and never enables the service. Run it again to
upgrade; a running service restarts.

Without `--config`, `keeper` uses the file its systemd unit starts with, so a
config that lives elsewhere needs a drop-in for the unit, not a flag on every
command. The default is `/etc/keeper/config.yaml`.

## Set up

Keeper sends Latch's approval requests to a private chat with your bot.
Approving or denying edits the same message with the outcome.

To set it up:

1. Create a bot with [@BotFather](https://t.me/BotFather). Create a root-only
   token file with `sudo install -m 600 /dev/null /etc/keeper/token`,
   then put the token in it.
2. Copy `/etc/keeper/config.example.yaml` to `/etc/keeper/config.yaml`.
   Set `token_file` to the token path. For a secrets manager's env file, also
   set `token_key` to the variable name. Set `owner_id: 0`.
3. Validate and start Keeper:

   ```sh
   sudo keeper validate
   sudo systemctl enable --now keeper
   ```

4. Send any message to your bot. Until it has an owner, the bot replies with a
   one-time code and a Copy command button. Run the command on the server, for
   example `sudo keeper pair ABCD-EFGH`. It names the account that got
   the code and asks you to confirm. It writes `owner_id`, and the running
   Keeper picks it up within a few seconds without a restart.
5. Check the setup with `sudo keeper doctor`.

A code works for 10 minutes and only for the account that received it, so
someone else messaging the bot first cannot pair. To pair a different account,
set `owner_id: 0` and restart Keeper.

Only the paired account gets replies, and only in a private chat. Enable
Telegram two-step verification because this account can approve server changes.
Keeper runs as root to reach the admin socket and manage the agent.
Keep its token in a root-only file outside the agent's reach.

## Chat with the agent

Configure `agent` to talk to your agent in the same chat, or remove that
section for approvals only. Each turn
runs as the agent's Linux account. The
[Telegram example](config/config.example.yaml) covers the settings and the
Latch change-tool permissions needed with Docker Agent's restricted mode.

A thread is meant to solve one issue and then be settled. `/settle`
closes the current one and clears the chat, and your next message starts a
new thread. Telegram only deletes messages from the last 48 hours, so Latch
clears the chat by itself 46 hours after its oldest message. If you have been
quiet for two hours by then, it settles the thread too; if not, the thread
goes on with an empty chat. A thread you have sent nothing to for 72 hours
counts as settled as well, and your next message starts a new one. Settled threads stay in `/threads`, listed after the open
ones, and tapping one opens it again. Keeper keeps up to 10 threads,
open and settled, each with its own Docker Agent database in the agent's home
(`~/.cagent/latch-sessions`) and a transcript in Keeper's state folder (`/var/lib/keeper`).
Past 10, Keeper deletes the one you used least recently, with its database and
transcript.

Answers stream with a Stop button. When the agent requests a change, the
approval message replaces its answer. Keeper writes that request from the
action itself. After your decision, the agent can check the result.

- `/threads` lists open and settled threads. Tapping one clears the
  chat, shows its messages again and continues it.
- `/settle` closes the current thread, clears the chat and starts fresh.
  Pending approval requests remain.
- `/stop` stops the current turn.
- `/login` signs the model provider in. It exists when `agent.login` is set.
- `/help` lists commands.

`/settle`, the automatic clearing and reopening a thread share one status note.
Keeper edits it each time instead of sending another, because Telegram cannot
delete messages older than 48 hours and a new note per thread would pile up. If
you clear the chat history by hand, the next command sends a fresh note.

Enable `agent.images` for photos and JPEG or PNG files only if the model
supports images. Albums arrive as one turn. Images go to the model provider
and remain in the thread database until Keeper deletes the thread;
text redaction does not apply to them.

Telegram bot chats are not end-to-end encrypted. Logs, files and images you
send pass through Telegram's servers.

## Automatic review

Asking you about every change is slow, and a tap you approve without reading
protects nothing. With `agent.review` set, a reviewer model checks each change
the agent asks for, and the ones it judges safe run without a tap. The
others show the usual message with Approve and Deny, plus a line saying why
you are asked ("Asking you: it changes the firewall."). Without `agent.review`,
every change asks you, as before.

The reviewer is a second Docker Agent run with no tools
([example](config/reviewer.example.yaml)), under the agent's account and with
the agent's own arguments, so it signs in the same way. For each change it sees
your last six messages in the thread and the exact change, and answers
`SAFE` or `ASK`. It says `SAFE` only when your messages ask for the change,
the change does no more than that, and it is easy to undo. It never sees the
agent's own reasoning.

What decides, in order:

1. **Always asks you, without a reviewer:** web requests (`http_request`),
   `file_delete`, `docker_remove`, files and folders in system locations
   (`/etc`, `/usr`, `/boot`, `/root`, Latch's own state, cron) or named
   `.ssh`, `sudoers` or like a key file, and the `ssh` and Latch services. A model reading text the agent wrote is the weak
   spot, so these never depend on its answer.
2. **The reviewer:** `SAFE` runs the change. `ASK` asks you.
3. **Everything else asks you:** a reviewer that fails, times out, answers
   with anything but one clear line, or a change too large for the reviewer to
   read in full. The review can never approve more than the answer `SAFE`.

A change the review approved shows "approved automatically" in its message,
the agent is told how it ended like after your own tap, and the request
records `decided_via: auto`. The reviewer's reason goes to the
`keeper` log (`journalctl -u keeper`), and so does the cause
when a review fails, times out or gives an answer that cannot be read. Blocked paths,
excluded containers, backups and the audit log work as before; the review only
replaces your tap.

The review is a model, not a guarantee: text inside a change, such as a file
diff, can try to talk it into `SAFE`. That is why the floor above exists.
Every review sends your last messages and the change
(including file diffs) to the same model provider as the agent, and costs one
extra model call per change.

## Sign in to the model

With `agent.login: chatgpt`, `/login` signs the agent in to a ChatGPT account.
Use it for the first sign-in and again when it expires. A turn that fails
because the sign-in is gone tells you to send `/login`.

1. Send `/login` and tap Sign in with ChatGPT. Set Telegram to open links in
   your own browser first (on iPhone, Settings, Data and Storage, Open Links
   In; on Android, Settings, Chat Settings, In-App Browser). Telegram's
   built-in browser cannot finish the sign-in, and the sign-in request lives
   in the browser that opens the link, so moving to another browser from
   there loses it.
2. Approve the sign-in. The browser then shows an error page, because OpenAI
   only allows the redirect `http://localhost:1455/...`, which is your own
   device. Tap the address bar and copy the full address.
3. Paste it into the chat. Keeper deletes your message at once, because the
   address holds a one-time code. It exchanges the code, writes
   `chatgpt-auth.json` in the agent's Docker Agent config directory as the
   agent's account, and runs `docker-agent doctor` to check the result.

The link works for 10 minutes. Docker Agent refreshes the login itself after
that. Keeper never sends the tokens to the model or the chat. The pasted
address passes through Telegram's servers before Keeper deletes it. Its code
works once, and only with a secret that Keeper holds in memory, so the address
is useless to anyone else.

## Moving from `latch-telegram`

Keeper replaces the `latch-telegram` program that shipped with Latch before
Latch 0.34. Nothing in the chat changes; the names do:

| Before | Now |
| --- | --- |
| `latch-telegram` program and service | `keeper` |
| `/etc/latch/telegram.yaml` | `/etc/keeper/config.yaml` (or wherever your unit points) |
| `/var/lib/latch-telegram` | `/var/lib/keeper` |

To move over: stop and disable `latch-telegram`, install Keeper, move the state
folder (`sudo mv /var/lib/latch-telegram /var/lib/keeper`), copy your config to
the new place, start `keeper`, check `sudo keeper doctor`, then remove
`/etc/systemd/system/latch-telegram.service`, `/usr/local/bin/latch-telegram`
and any drop-in under `latch-telegram.service.d`. The threads and the
`owner_id` pairing carry over; the agent's own sessions stay where they are
(`~/.cagent/latch-sessions`).

## License

[Apache-2.0](LICENSE).
