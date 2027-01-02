# Runtime includes third-party build paths, SSH parser constants and certifi's public CA bundle.
require "digest"
require "open3"
app = ARGV.fetch(0)
runtime = app + "/Contents/Resources/Runtime/"
reviewed = File.readlines("Distribution/runtime-reviewed.sha256", chomp: true).to_h do |line|
  hash, path = line.split("  ", 2)
  [path, hash]
end
Dir.glob(app + "/**/*", File::FNM_DOTMATCH).each do |file|
  abort "Unexpected payload: #{file}" if file.match?(%r{/(Packs|voice\.bin|.*\.(gamedubpack|wav|log|key|known_hosts|safetensors))$}i)
  next unless File.file?(file)
  bytes = File.binread(file)
  abort "Local home path: #{file}" if bytes.include?(Dir.home + "/")
  next unless file.end_with?(".pem") || bytes.match?(%r{/Users/|BEGIN [A-Z ]*PRIVATE KEY|ssh-ed25519 |gh[pousr]_[a-zA-Z0-9]{36}|sk-proj-[a-zA-Z0-9_-]{40}})
  relative = file.delete_prefix(runtime)
  next if reviewed[relative] == Digest::SHA256.hexdigest(bytes)
  if relative == "lib/libpython3.12.dylib"
    # The embedded library is timestamped again on every build.
    details, result = Open3.capture2e("codesign", "-dvvv", file)
    next if result.success? && details.include?("CandidateCDHashFull sha256=d3d21c61f980fd103c06315dad5fd5807ec1ce148cc94318e7f89370c5a13560") &&
            system("codesign", "--verify", "--strict", file)
  end
  abort "Review required: #{file}"
end
