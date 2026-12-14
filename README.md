# barOS — Custom OLED TouchBar OS for MacBook Pro 16" (2019)

Native Swift 6.1 + Objective-C (`DFRFoundation`) + Metal GPU daemon that replaces macOS's stock Touch Bar with a true-black `#000000` 2008×60 px @ 60 Hz OLED interface.

- **Installed on `macbook-pro`:** `/Applications/BarOS.app` (`630 KB` binary, `1.1 MB` bundle) + `~/.local/bin/barctl` (`96 KB`)
- **Measured footprint:** `0.0%` idle CPU (0 FPS static, 60 FPS Metal GPU only during gestures/FFT/waves), `~16–28 MB` RAM
- **IPC Bus:** Unix domain socket `/tmp/touchbar-os.sock` (NDJSON)

## Gestures & Layers
- **2-finger horizontal slide anywhere:** Smooth CoreAudio volume + neon liquid wave
- **3-finger horizontal slide anywhere:** Smooth DisplayServices brightness
- **2-finger tap:** Media Play/Pause
- **Base layer:** Left quick-app switcher · Center media scrubber / live notifications · Right SMC hardware pulse (`°C`, `W`, `iGPU/dGPU`, `%`, clock)
- **Hold `Fn`:** Hardware toggles (`Caffeinate`, `Mic Mute`, `Aurora`, `Shot`, `Mute`, `Lock`, `Hide`)
- **Hold `⌘` (>240 ms):** Last 5 clipboard items
- **Hold `⌥` (>240 ms):** Context actions for frontmost app

## Build & Deploy to `macbook-pro`
```bash
rsync -az --delete --exclude build --exclude .git ./ macbook-pro:~/dev/touchbar-os/
ssh macbook-pro 'bash ~/dev/touchbar-os/build-mac.sh && pkill -TERM -x BarOS 2>/dev/null; sleep 0.4; open -g -a /Applications/BarOS.app'
```
