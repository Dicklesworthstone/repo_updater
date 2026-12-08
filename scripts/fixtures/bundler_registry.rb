# Build a small file:// RubyGems registry with real, importable gem archives.
require "fileutils"
require "rubygems/package"
require "tmpdir"
require "zlib"

registry = File.expand_path(ARGV.fetch(0))
phase = ARGV.fetch(1)
packages = {"ru-app" => %w[1.0], "ru-development" => %w[1.0], "ru-leaf" => %w[1.0]}
case phase
when "current"
when "app-update", "replacement"
  packages["ru-app"] << "1.5"
when "outdated"
  packages["ru-app"] += %w[1.5 2.1]
  packages["ru-development"] << "2.0"
  packages["ru-leaf"] << "1.1"
else
  abort "Unknown fixture phase #{phase}"
end

FileUtils.mkdir_p("#{registry}/gems")
FileUtils.mkdir_p("#{registry}/quick/Marshal.4.8")
index = []
Dir.mktmpdir("ru-gems") do |work|
  Dir.chdir(work) do
    FileUtils.mkdir_p("lib")
    packages.each do |name, versions|
      versions.each do |version|
        feature = name.tr("-", "_")
        mod = feature.split("_").map(&:capitalize).join
        origin = phase == "replacement" && name == "ru-app" && version == "1.5" ? "replaced" : "original"
        file = "lib/#{feature}.rb"
        File.write(file, "module #{mod}\n  VERSION = #{version.dump}\n  ORIGIN = #{origin.dump}\nend\n")
        spec = Gem::Specification.new do |s|
          s.name = name
          s.version = version
          s.authors = ["ru fixture"]
          s.summary = "ru fixture"
          s.files = [file]
          s.license = "MIT"
          s.add_dependency("ru-leaf", "~> 1.0") if name == "ru-app"
        end
        archive = "#{registry}/gems/#{spec.file_name}"
        Gem::Package.build(spec, true, false, archive) unless File.exist?(archive)
        File.binwrite("#{registry}/quick/Marshal.4.8/#{spec.full_name}.gemspec.rz", Zlib.deflate(Marshal.dump(spec)))
        index << [name, spec.version, "ruby"]
      end
    end
  end
end
# Native default-command coverage uses the Rake shipped with the test Ruby.
if ENV["RU_FIXTURE_INCLUDE_RAKE"] == "1"
  rake = Gem::Specification.find_by_name("rake").dup
  Dir.chdir(rake.full_gem_path) do
    # Distribution gemspecs can omit installed library paths.
    rake.files = Dir.glob("{lib,#{rake.bindir}}/**/*").select { |f| File.file?(f) }
    archive = "#{registry}/gems/#{rake.file_name}"
    Gem::Package.build(rake, true, false, archive) unless File.exist?(archive)
    File.binwrite("#{registry}/quick/Marshal.4.8/#{rake.full_name}.gemspec.rz", Zlib.deflate(Marshal.dump(rake)))
    index << [rake.name, rake.version, rake.platform.to_s]
  end
end
latest = index.group_by(&:first).values.map { |rows| rows.max_by { |r| r[1] } }
{"specs" => index, "latest_specs" => latest, "prerelease_specs" => []}.each do |name, rows|
  Zlib::GzipWriter.open("#{registry}/#{name}.4.8.gz") { |f| f.write(Marshal.dump(rows.sort)) }
end
