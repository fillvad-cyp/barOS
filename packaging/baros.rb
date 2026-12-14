cask "baros" do
  version "0.4.2"
  # Update from SHA256SUMS.txt attached to each GitHub Release tag
  sha256 :no_check

  url "https://github.com/fillvad-cyp/barOS/releases/download/v#{version}/BarOS-#{version}-universal.zip"
  name "BarOS"
  desc "True-black OLED Touch Bar OS powered by Metal GPU shaders"
  homepage "https://github.com/fillvad-cyp/barOS"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :ventura"

  app "BarOS.app"
  binary "#{appdir}/BarOS.app/Contents/MacOS/barctl"

  uninstall quit: "io.github.fillvad-cyp.baros"

  zap trash: [
    "~/.config/baros",
    "/tmp/touchbar-os.sock",
  ]

  caveats <<~EOS
    BarOS is ad-hoc signed (open-source, without Apple Developer notarization).
    Install with `--no-quarantine` to skip macOS Gatekeeper quarantine:
      brew install --cask --no-quarantine fillvad-cyp/tap/baros

    If macOS reports the app is damaged or cannot be verified, run once:
      xattr -cr /Applications/BarOS.app

    Optional: grant Accessibility permission (BarOS Menu Bar -> Grant Accessibility)
    for keyboard Micro-FX, Dock unread badges, and app-context shortcuts (⌥).
  EOS
end
