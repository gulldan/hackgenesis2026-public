# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Application
    class ReleasePublisherTest < Minitest::Test
      MARKER = ReleasePublisher::OWNER_MARKER
      CONTENT = ReleasePublisher::OWNER_MARKER_CONTENT

      def setup
        @publisher = ReleasePublisher.new
      end

      def test_first_publication_moves_the_stage_into_place
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "integration")
          stage = stage_tree(directory, "v1")

          assert_equal destination, @publisher.publish(stage: stage, destination: destination)
          assert_equal "v1", File.read(File.join(destination, "service.rb"))
          refute_path_exists stage
          assert_equal ["integration", File.basename(@publisher.lock_path(destination))].sort, Dir.children(directory).sort
        end
      end

      def test_replacement_keeps_exactly_one_previous_owned_tree
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "integration")
          previous = @publisher.previous_path(destination)
          %w[v1 v2 v3].each do |version|
            @publisher.publish(stage: stage_tree(directory, version), destination: destination)
          end

          assert_equal "v3", File.read(File.join(destination, "service.rb"))
          assert_equal "v2", File.read(File.join(previous, "service.rb"))
          assert_equal ["integration", File.basename(previous), File.basename(@publisher.lock_path(destination))].sort, Dir.children(directory).sort
        end
      end

      def test_unmanaged_directories_and_symlinks_are_refused_untouched
        Dir.mktmpdir do |directory|
          foreign = File.join(directory, "foreign")
          FileUtils.mkdir_p(foreign)
          File.write(File.join(foreign, "keep.txt"), "keep")
          link = File.join(directory, "link")
          File.symlink(foreign, link)
          stage = stage_tree(directory, "v1")

          [foreign, link].each do |destination|
            error = assert_raises(ReleasePublisher::DestinationError) do
              @publisher.publish(stage: stage, destination: destination)
            end
            assert_match(/refusing/, error.message)
          end
          assert_equal "keep", File.read(File.join(foreign, "keep.txt"))
          assert_equal foreign, File.readlink(link)
          assert_path_exists stage
        end
      end

      def test_a_symlinked_owner_marker_does_not_grant_ownership
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "integration")
          FileUtils.mkdir_p(destination)
          external = File.join(directory, "external-marker")
          File.write(external, CONTENT)
          File.symlink(external, File.join(destination, MARKER))

          assert_raises(ReleasePublisher::DestinationError) { @publisher.validate_destination(destination) }
          assert_equal CONTENT, File.read(external)
        end
      end

      def test_a_foreign_tree_at_the_previous_path_is_refused
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "integration")
          previous = @publisher.previous_path(destination)
          @publisher.publish(stage: stage_tree(directory, "v1"), destination: destination)
          FileUtils.mkdir_p(previous)
          File.write(File.join(previous, "keep.txt"), "keep")

          assert_raises(ReleasePublisher::DestinationError) do
            @publisher.publish(stage: stage_tree(directory, "v2"), destination: destination)
          end
          assert_equal "v1", File.read(File.join(destination, "service.rb"))
          assert_equal "keep", File.read(File.join(previous, "keep.txt"))
        end
      end

      def test_a_failed_generation_leaves_the_published_tree_and_no_stage_behind
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "integration")
          @publisher.publish(stage: stage_tree(directory, "v1"), destination: destination)
          compiled = Struct.new(:compilation, :diagnostics) do
            def success?
              true
            end
          end.new(Object.new, [])
          compiler = Object.new
          compiler.define_singleton_method(:call) { |**| compiled }
          emitter = Object.new
          emitter.define_singleton_method(:call) { |**| raise Emission::EmissionError, "boom" }

          result = GenerateIntegration.new(compiler: compiler, emitter: emitter).call(
            spec_path: "unused.yaml", provider_name: "durability", profile: Object.new, output_dir: destination
          )

          refute_predicate result, :success?
          assert_equal "EMIT-001", result.diagnostics.last.code
          assert_equal "v1", File.read(File.join(destination, "service.rb"))
          assert_equal ["integration", File.basename(@publisher.lock_path(destination))].sort, Dir.children(directory).sort
        end
      end

      def test_failed_install_restores_the_previous_output
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "integration")
          @publisher.publish(stage: stage_tree(directory, "v1"), destination: destination)
          stage = stage_tree(directory, "v2")
          rename = File.method(:rename)
          fail_install = lambda do |from, to|
            raise Errno::EACCES, "injected installation failure" if from == stage

            rename.call(from, to)
          end
          begin
            File.define_singleton_method(:rename, fail_install)
            assert_raises(Errno::EACCES) { @publisher.publish(stage: stage, destination: destination) }
          ensure
            File.define_singleton_method(:rename, rename)
          end
          assert_equal "v1", File.read(File.join(destination, "service.rb"))
          assert_equal "v2", File.read(File.join(stage, "service.rb"))
        end
      end

      def test_interrupted_publication_is_recovered_on_the_next_call
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "integration")
          File.rename(stage_tree(directory, "v1"), @publisher.previous_path(destination))
          @publisher.publish(stage: stage_tree(directory, "v2"), destination: destination)
          assert_equal "v2", File.read(File.join(destination, "service.rb"))
          assert_equal "v1", File.read(File.join(@publisher.previous_path(destination), "service.rb"))
        end
      end

      def test_concurrent_publishers_leave_two_complete_versions
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "integration")
          stages = %w[v1 v2].map { |version| stage_tree(directory, version) }
          threads = stages.map do |stage|
            Thread.new { ReleasePublisher.new.publish(stage: stage, destination: destination) }
          end
          threads.each(&:value)
          versions = [destination, @publisher.previous_path(destination)].map do |path|
            assert_equal CONTENT, File.read(File.join(path, MARKER))
            File.read(File.join(path, "service.rb"))
          end
          assert_equal %w[v1 v2], versions.sort
        end
      end

      def test_symlinked_lock_cannot_redirect_writes
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "integration")
          foreign = File.join(directory, "foreign")
          File.write(foreign, "keep")
          File.symlink(foreign, @publisher.lock_path(destination))
          assert_raises(ReleasePublisher::DestinationError) do
            @publisher.publish(stage: stage_tree(directory, "v1"), destination: destination)
          end
          assert_equal "keep", File.read(foreign)
        end
      end

      private

      def stage_tree(directory, version)
        stage = Dir.mktmpdir(".stage-", directory)
        File.write(File.join(stage, "service.rb"), version)
        File.write(File.join(stage, MARKER), CONTENT)
        stage
      end
    end
  end
end
