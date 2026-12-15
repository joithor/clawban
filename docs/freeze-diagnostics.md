# When Clawban freezes

Clawban watches its own main thread. If the main thread stays blocked for more than 2 seconds, Clawban records:

- how long the main thread was blocked,
- the last thing the app marked itself as doing (for example `AgentMonitor.pollOnce`),
- the main thread's call stack.

It records again at 10 s and 30 s. If the stack moves between reports, the app is stuck in a loop. If it stays the same, the app is waiting on something. When the main thread responds again, Clawban logs how long the hang lasted.

The reports go to two places:

- `~/Library/Logs/Clawban/hangs.log`, which is kept under about 1 MB. The previous file is kept as `hangs.1.log`.
- The unified log, under subsystem `Clawban`, category `hang`.

macOS also sends Clawban hang reports through MetricKit, up to a day later. Clawban saves them next to the log as `diagnostics-*.json`.

None of these files contains card text, tokens or keys. They hold only timings, fixed activity names and code addresses.

## Steps to send someone whose Clawban freezes

Please do these while Clawban is frozen, before you force-quit it:

1. Open Terminal. Run this command and wait about 10 seconds until it finishes:

   ```bash
   sample Clawban 10 -file ~/Desktop/clawban-sample.txt
   ```

2. Then force-quit Clawban as usual.
3. Collect Clawban's own hang log and the system log from the last hour:

   ```bash
   /usr/bin/log show --last 1h --predicate 'subsystem == "Clawban"' > ~/Desktop/clawban-log.txt
   ```

   ```bash
   ditto -c -k --keepParent ~/Library/Logs/Clawban ~/Desktop/clawban-logs.zip
   ```

   ```bash
   ls ~/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports | grep -i clawban
   ```

   The last command lists any hang reports macOS wrote when you force-quit (files ending in `.hang`, `.spin` or `.ips`). Copy those to the Desktop too. You can also find them in Console → Diagnostic Reports.

4. Send back:
   - `clawban-sample.txt`, the most useful file,
   - `clawban-log.txt`,
   - `clawban-logs.zip` (it holds `hangs.log`, any `diagnostics-*.json` and the Linear `sync.log`), and any `.hang`/`.ips` files,
   - the Clawban version (Clawban → About Clawban), your Mac model and macOS version,
   - roughly how many boards and cards you have, and what you were doing when it froze.

Use `/usr/bin/log` with the full path. In zsh, `log` on its own runs a different, built-in command.

If Clawban is already gone, steps 3 and 4 still help: `hangs.log` and the system log keep the earlier reports. The system log keeps them for a few days only, so collect it soon after the freeze.

## Reading a report

`hangs.log` entries look like this:

```
2026-12-15T20:46:33Z [com.sidpremkumar.clawban 0.1.0 (202612151200)] Main thread blocked for 2.2 s. Last marked activity: AgentMonitor.pollOnce (2.4 s ago)
   0  libsystem_kernel.dylib +0x4308  __semwait_signal +8
   ...
   3  Clawban +0x264dd4  AppStore.publishChanges(from:) +216
```

Each frame shows the image, the offset into it and the nearest symbol. Release builds keep their symbols, so Clawban frames are named. If a frame shows only an offset, use the build with the version in brackets: `atos -o Clawban.app/Contents/MacOS/Clawban -l 0x100000000 <0x100000000 + offset>`.

To check the watchdog yourself, run a demo copy with `-demo -demo-hang 4`. It blocks the main thread for 4 seconds, 5 seconds after launch. Demo runs write to `$TMPDIR/clawban-demo-hangs.log` instead of `~/Library/Logs`.
