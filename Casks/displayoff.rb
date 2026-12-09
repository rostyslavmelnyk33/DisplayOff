cask "displayoff" do
  version "1.5"
  sha256 "4cd5ce730941439ef58e1b3043b257d35b1e9461dd7a4c99824e6b4d7e7ca382"

  url "https://github.com/rostyslavmelnyk33/DisplayOff/releases/download/v#{version}/DisplayOff.dmg"
  name "DisplayOff"
  desc "Turn displays off and arrange them from the menu bar"
  homepage "https://github.com/rostyslavmelnyk33/DisplayOff"

  depends_on arch: :arm64
  depends_on macos: :ventura

  app "DisplayOff.app"

  uninstall quit: "local.displayoff"

  zap trash: "~/Library/Preferences/local.displayoff.plist"

  caveats <<~EOS
    DisplayOff isn't notarized by Apple, so macOS blocks it the first time.
    Open it once, then go to System Settings > Privacy & Security and click Open Anyway.
  EOS
end
