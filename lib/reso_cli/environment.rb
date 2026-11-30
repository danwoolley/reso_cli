# Where reso_cli keeps things on this computer, and the tools it looks for.
# Uses only Ruby's standard library, so `reso_cli doctor` can load it before reso_cli's gems
# are installed.

# reso_cli's files, MLS data and output are UTF-8. Ruby otherwise takes the encoding for
# files it reads and output it captures from the shell's locale, which is plain ASCII under
# LANG=C / POSIX (common in containers, cron and CI), and then fails on the first non-ASCII
# character (✓, an accented name, a curly quote in a listing's remarks).
Encoding.default_external = Encoding::UTF_8

module ResoCli
  APP_ROOT  = File.expand_path("../..", __dir__)
  # Where MLS configs lived before they moved out of the repo; migrated automatically
  # (RESO_CLI_LEGACY_CONFIG overrides it; the test suite uses that to stay isolated)
  LEGACY_CONFIG_PATH = ENV["RESO_CLI_LEGACY_CONFIG"] || File.join(APP_ROOT, "config", "mls.yml")
  # Metadata cache (RESO_CLI_CACHE_DIR overrides it; the test suite uses that to stay isolated)
  CACHE_DIR = File.expand_path(ENV["RESO_CLI_CACHE_DIR"].to_s.empty? ? "~/.cache/mls" : ENV["RESO_CLI_CACHE_DIR"])

  # Resolve a path the user typed relative to the folder they ran reso_cli from
  # (the ./reso_cli wrapper changes into the repo folder before running).
  def self.user_path(path)
    File.expand_path(path, ENV["RESO_CLI_PWD"].to_s.empty? ? Dir.pwd : ENV["RESO_CLI_PWD"])
  end

  # The MLS config file:
  #   $RESO_CLI_CONFIG, or $XDG_CONFIG_HOME/reso_cli/mls.yml, or ~/.config/reso_cli/mls.yml
  def self.resolve_config_path
    return user_path(ENV["RESO_CLI_CONFIG"]) unless ENV["RESO_CLI_CONFIG"].to_s.empty?

    base = ENV["XDG_CONFIG_HOME"].to_s.empty? ? "~/.config" : ENV["XDG_CONFIG_HOME"]
    File.expand_path(File.join(base, "reso_cli", "mls.yml"))
  end

  # A Chrome-family browser that can print to PDF headlessly ($RESO_CLI_CHROME overrides)
  def self.chrome_path
    override = ENV["RESO_CLI_CHROME"].to_s
    return(File.executable?(override) ? override : nil) unless override.empty?

    mac = ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
           "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
           "/Applications/Chromium.app/Contents/MacOS/Chromium"]
    found = mac.find { |p| File.executable?(p) }
    return found if found

    %w[google-chrome google-chrome-stable chromium chromium-browser microsoft-edge].each do |cmd|
      path = which(cmd)
      return path if path
    end
    nil
  end

  # Full path of a command on $PATH, or nil
  def self.which(cmd)
    ENV["PATH"].to_s.split(File::PATH_SEPARATOR).each do |dir|
      path = File.join(dir, cmd)
      return path if File.file?(path) && File.executable?(path)
    end
    nil
  end
end
