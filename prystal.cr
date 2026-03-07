#!/usr/bin/env crystal

# Prystal compiler wrapper
# Preprocesses .cr files (inserting `; end` based on indentation),
# then passes them to the Crystal compiler.
# Uses BrokenSourceFixer from prystalline — single shared implementation.

require "file_utils"
require "digest/md5"
require "./prystalline/src/crystalline/broken_source_fixer"

module Prystal
	# Maps preprocessed cache paths back to original source paths (for error messages).
	# Line numbers need no mapping since `; end` preserves line count.
	@@preprocessed_to_original = {} of String => String

	def self.preprocess(source : String) : String
		Crystalline::BrokenSourceFixer.fix(source)
	end

	def self.register_path(preprocessed_path : String, original_path : String)
		@@preprocessed_to_original[preprocessed_path] = original_path
	end

	def self.translate_paths(output : String) : String
		translated = output
		@@preprocessed_to_original.each do |preprocessed, original|
			translated = translated.gsub(preprocessed, original)
		end
		# Also catch cache paths not explicitly registered (e.g. from required files)
		# Pattern: /home/.../.cache/prystal/HASH/relative/path.cr → relative/path.cr
		translated = translated.gsub(/\/[^\s:]*?\/\.cache\/prystal\/[a-f0-9]{32}\/([^\s:]+\.cr)/) do |_, match|
			match[1]
		end
		translated
	end

	class Wrapper
		def self.handle_preview(args : Array(String))
			if args.empty?
				STDERR.puts "Usage: prystalc preview <file.cr>"
				exit 1
			end

			source_file = args[0]

			unless File.exists?(source_file)
				STDERR.puts "Error: File '#{source_file}' not found"
				exit 1
			end

			unless source_file.ends_with?(".cr")
				STDERR.puts "Error: File must have .cr extension"
				exit 1
			end

			puts Prystal.preprocess(File.read(source_file))
		end

		def self.run(args : Array(String))
			if args.size > 0 && args[0] == "preview"
				handle_preview(args[1..-1])
				return
			end

			source_file = args.find { |arg| arg.ends_with?(".cr") && !arg.starts_with?("-") }

			if source_file.nil?
				Process.exec("crystal", args)
				return
			end

			base_dir = Dir.current
			cache_key = Digest::MD5.hexdigest(base_dir)
			cache_home = ENV["XDG_CACHE_HOME"]? || File.expand_path("~/.cache")
			temp_base = File.join(cache_home, "prystal", cache_key)
			prystalc_mtime = File.info(Process.executable_path.not_nil!).modification_time

			# Preprocess user code only; lib/ (shards) is never touched
			dirs_to_process = [] of String
			dirs_to_process << "src" if Dir.exists?(File.join(base_dir, "src"))
			dirs_to_process << "." if !source_file.includes?("/src/")

			dirs_to_process.each do |dir|
				preprocess_directory(
					File.join(base_dir, dir),
					File.join(temp_base, dir),
					base_dir,
					prystalc_mtime,
				)
			end

			source_relative = Path.new(File.expand_path(source_file)).relative_to(base_dir).to_s
			preprocessed_main = File.join(temp_base, source_relative)

			if !File.exists?(preprocessed_main) && File.exists?(source_file)
				preprocessed_main = File.join(temp_base, File.basename(source_file))
			end

			Prystal.register_path(preprocessed_main, source_relative)

			new_args = args.map { |arg| arg == source_file ? preprocessed_main : arg }

			# Set CRYSTAL_PATH: preprocessed src, original lib, default crystal path
			io = IO::Memory.new
			Process.run("crystal", ["env", "CRYSTAL_PATH"], output: io)
			default_crystal_path = io.to_s.strip

			env_path_parts = [] of String
			env_path_parts << File.join(base_dir, "lib") if Dir.exists?(File.join(base_dir, "lib"))
			env_path_parts << File.join(temp_base, "src") if Dir.exists?(File.join(base_dir, "src"))
			env_path_parts << temp_base
			env_path_parts << default_crystal_path
			original_crystal_path = ENV["CRYSTAL_PATH"]?
			env_path_parts << original_crystal_path if original_crystal_path

			ENV["CRYSTAL_PATH"] = env_path_parts.join(":")

			exec_crystal_with_path_translation(new_args)
		end

		private def self.preprocess_directory(source_dir : String, target_dir : String, base_dir : String, prystalc_mtime : Time)
			return unless Dir.exists?(source_dir)
			Dir.mkdir_p(target_dir)

			all_files = Dir.glob(File.join(source_dir, "**/*")).select { |f| File.file?(f) }
			ignored = git_ignored_files(all_files, base_dir)

			cr_files = all_files.select(&.ends_with?(".cr")).reject { |f| ignored.includes?(f) }
			other_files = all_files.reject(&.ends_with?(".cr")).reject { |f| ignored.includes?(f) }

			# Remove stale cached files whose source no longer exists
			source_relative_paths = all_files.map { |f| Path.new(f).relative_to(source_dir).to_s }.to_set
			if Dir.exists?(target_dir)
				Dir.glob(File.join(target_dir, "**/*")).each do |cached_file|
					next unless File.file?(cached_file)
					relative_path = Path.new(cached_file).relative_to(target_dir).to_s
					File.delete(cached_file) unless source_relative_paths.includes?(relative_path)
				end
			end

			cr_files.each do |file_path|
				relative_from_base = Path.new(file_path).relative_to(base_dir).to_s
				relative_path = Path.new(file_path).relative_to(source_dir).to_s
				target_file = File.join(target_dir, relative_path)

				Dir.mkdir_p(File.dirname(target_file))
				Prystal.register_path(target_file, relative_from_base)

				needs_write = !File.exists?(target_file) ||
					File.info(file_path).modification_time > File.info(target_file).modification_time ||
					prystalc_mtime > File.info(target_file).modification_time

				if needs_write
					File.write(target_file, Prystal.preprocess(File.read(file_path)))
				end
			end

			# Copy non-.cr files as-is (shard.yml, etc — macros may need them)
			other_files.each do |file_path|
				relative_path = Path.new(file_path).relative_to(source_dir).to_s
				target_file = File.join(target_dir, relative_path)

				next if Dir.exists?(target_file)

				needs_copy = !File.exists?(target_file) ||
					File.info(file_path).modification_time > File.info(target_file).modification_time

				if needs_copy
					Dir.mkdir_p(File.dirname(target_file))
					File.copy(file_path, target_file)
				end
			end
		end

		# Ask git which files are ignored, in one batch call.
		# Returns a Set of absolute paths that are gitignored.
		private def self.git_ignored_files(paths : Array(String), repo_dir : String) : Set(String)
			return Set(String).new if paths.empty?

			input = paths.join('\n')
			output = IO::Memory.new
			status = Process.run("git", ["check-ignore", "--stdin"],
				input: IO::Memory.new(input), output: output, error: Process::Redirect::Close,
				chdir: repo_dir)

			if status.success?
				output.to_s.lines.map(&.strip).reject(&.empty?).to_set
			else
				Set(String).new
			end
		end

		private def self.exec_crystal_with_path_translation(args : Array(String))
			stdout = IO::Memory.new
			stderr = IO::Memory.new

			status = Process.run("crystal", args, output: stdout, error: stderr)

			print stdout.to_s unless stdout.to_s.empty?

			error_output = stderr.to_s
			unless error_output.empty?
				STDERR.print Prystal.translate_paths(error_output)
			end

			exit(status.exit_code)
		end
	end
end

Prystal::Wrapper.run(ARGV)
