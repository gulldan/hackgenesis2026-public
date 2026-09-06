# frozen_string_literal: true

require "fileutils"

module PayCompiler
  module Application
    # Moves a staged output tree into place and keeps the tree it displaced
    # beside it. It never touches a directory PayCompiler did not create: the
    # owner marker written into every published tree is the only thing that
    # grants permission to replace or remove a path.
    class ReleasePublisher
      class DestinationError < ArgumentError; end

      OWNER_MARKER = ".paycompiler-output"
      OWNER_MARKER_CONTENT = "paycompiler-output-v1\n"

      def validate_destination(destination)
        status = lstat(destination)
        return if status.nil?
        if status.symlink?
          raise DestinationError, "refusing output symlink #{destination}: PayCompiler never follows or replaces output symlinks"
        end

        refuse_unmanaged!(destination)
      end

      # Writers serialize on a stable sibling inode. Two renames still leave a
      # short reader-visible gap; this is rollback/recovery, not atomic exchange
      # or a power-loss durability guarantee.
      def publish(stage:, destination:)
        File.open(lock_path(destination), File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |lock|
          raise DestinationError, "refusing non-file publication lock" unless lock.stat.file?

          lock.flock(File::LOCK_EX)
          publish_locked(stage, destination)
        end
      rescue Errno::ELOOP
        raise DestinationError, "refusing publication lock symlink #{lock_path(destination)}"
      end

      def lock_path(destination)
        File.join(File.dirname(destination), ".#{File.basename(destination)}.paycompiler-publish.lock")
      end

      def previous_path(destination)
        File.join(File.dirname(destination), ".#{File.basename(destination)}.paycompiler-previous")
      end

      private

      def publish_locked(stage, destination)
        validate_destination(destination)
        refuse_unmanaged!(stage)
        previous = previous_path(destination)
        refuse_unmanaged!(previous) if lstat(previous)
        # A killed publisher may have displaced the old tree without installing
        # the stage. Restore it before starting a new publication.
        File.rename(previous, destination) if !lstat(destination) && lstat(previous)
        displaced = false
        if lstat(destination)
          FileUtils.remove_entry(previous) if lstat(previous)
          File.rename(destination, previous)
          displaced = true
        end
        begin
          File.rename(stage, destination)
        rescue StandardError, Interrupt
          restore_previous(previous, destination) if displaced
          raise
        end
        destination
      end

      def restore_previous(previous, destination)
        File.rename(previous, destination)
      rescue SystemCallError => error
        raise DestinationError, "publication rollback failed: #{error.class}; previous output retained at #{previous}"
      end

      def refuse_unmanaged!(path)
        return if owned?(path)

        raise DestinationError, "refusing unmanaged output #{path}: move it aside before generation"
      end

      def owned?(path)
        return false unless lstat(path)&.directory?

        marker = File.join(path, OWNER_MARKER)
        lstat(marker)&.file? && File.binread(marker, OWNER_MARKER_CONTENT.bytesize + 1) == OWNER_MARKER_CONTENT
      rescue SystemCallError
        false
      end

      def lstat(path)
        File.lstat(path)
      rescue Errno::ENOENT
        nil
      end
    end
  end
end
