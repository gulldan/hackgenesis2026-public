# frozen_string_literal: true

require "tempfile"

module PayCompiler
  module AtomicFile
    DEFAULT_MODE = 0o600
    UNSUPPORTED_DIRECTORY_FSYNC = [Errno::EISDIR, Errno::EINVAL, Errno::ENOTSUP].freeze

    class Writer
      def initialize(rename: File.method(:rename))
        @rename = rename
      end

      def write(path, content, mode: nil)
        raise ArgumentError, "atomic write destination must not be empty" if path.to_s.empty?

        destination = File.expand_path(path.to_s)
        directory = File.dirname(destination)
        permissions = existing_mode(destination) || mode || DEFAULT_MODE

        Tempfile.create([".#{File.basename(destination)}-", ".tmp"], directory, binmode: true) do |temporary|
          temporary.chmod(permissions)
          temporary.write(content)
          temporary.flush
          temporary.fsync
          temporary.close
          @rename.call(temporary.path, destination)
          AtomicFile.fsync_directory(directory)
        end

        path.to_s
      end

      private

      def existing_mode(path)
        status = File.lstat(path)
        status.file? ? status.mode & 0o777 : nil
      rescue Errno::ENOENT
        nil
      end
    end

    module_function

    def write(path, content, mode: nil)
      Writer.new.write(path, content, mode: mode)
    end

    def fsync_directory(directory)
      File.open(directory.to_s, File::RDONLY) { |handle| handle.fsync }
    rescue *UNSUPPORTED_DIRECTORY_FSYNC
      nil
    end
  end
end
