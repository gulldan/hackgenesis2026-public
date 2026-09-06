# frozen_string_literal: true

require "digest"
require "json"
require "bigdecimal"
require "date"

module PayCompiler
  module Application
    module BuildIdentity
      module_function

      def compiler_digest
        return @compiler_digest if defined?(@compiler_digest)

        root = File.expand_path("../..", __dir__)
        paths = [File.join(root, "pay_compiler.rb"), *Dir[File.join(root, "pay_compiler", "**", "*.rb")]].uniq.sort
        @compiler_digest = digest_files(paths, relative_to: root).freeze
      end

      def profile_digest(profile)
        return profile.source_digest if profile.source_digest
        return unless File.file?(profile.path)

        Digest::SHA256.file(profile.path).hexdigest
      end

      def mir_digest(program)
        Digest::SHA256.hexdigest(JSON.generate(canonical_value(program), max_nesting: false))
      end

      def digest_files(paths, relative_to:)
        paths.each_with_object(Digest::SHA256.new) do |path, digest|
          digest.update(path.delete_prefix("#{relative_to}/"))
          digest.update("\0")
          digest.update(File.binread(path))
          digest.update("\0")
        end.hexdigest
      end
      private_class_method :digest_files

      # The human-readable MIR printer intentionally omits backend metadata and
      # several provenance fields. Emission consumes those fields, so an
      # integrity digest must cover the complete typed object graph instead.
      # Type tags prevent collisions such as :amount vs "amount", while sorted
      # hash entries make the digest independent of insertion order.
      def canonical_value(value)
        case value
        when nil
          ["nil"]
        when true, false
          ["boolean", value]
        when String
          ["string", value]
        when Symbol
          ["symbol", value.to_s]
        when Integer
          ["integer", value.to_s]
        when Float
          ["float64", [value].pack("G").unpack1("H*")]
        when BigDecimal
          ["decimal", value.to_s("F")]
        when Rational
          ["rational", value.numerator.to_s, value.denominator.to_s]
        when Time
          ["time", value.to_i.to_s, value.nsec.to_s, value.utc_offset.to_s]
        when Date
          ["date", value.iso8601]
        when Array
          ["array", value.map { |entry| canonical_value(entry) }]
        when Hash
          entries = value.map { |key, entry| [canonical_value(key), canonical_value(entry)] }
          ["hash", entries.sort_by { |entry| JSON.generate(entry, max_nesting: false) }]
        else
          canonical_data(value)
        end
      end
      private_class_method :canonical_value

      def canonical_data(value)
        unless value.class.respond_to?(:members) && value.respond_to?(:to_h)
          raise TypeError, "unsupported MIR digest value: #{value.class}"
        end

        members = value.class.members.map do |member|
          [member.to_s, canonical_value(value.public_send(member))]
        end
        ["data", value.class.name.to_s, members]
      end
      private_class_method :canonical_data
    end
  end
end
