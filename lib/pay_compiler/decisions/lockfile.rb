# frozen_string_literal: true

require "digest"
require "fileutils"
require "yaml"
require_relative "../atomic_file"
require_relative "question"

module PayCompiler
  module Decisions
    # A recorded human decision. +spec_digest+ is the digest of the
    # specification the answer was given for, which is what makes staleness
    # detectable instead of silent.
    Answer = Data.define(:question_id, :code, :subject, :pointer, :value, :spec_digest, :note) do
      def initialize(question_id:, value:, code: nil, subject: nil, pointer: nil, spec_digest: nil, note: nil)
        raise ArgumentError, "answer question_id must not be empty" if question_id.to_s.strip.empty?
        raise ArgumentError, "answer value must not be empty" if value.to_s.strip.empty?

        super(
          question_id: question_id.to_s,
          code: code.nil? ? nil : code.to_s.tr("_", "-").upcase,
          subject: subject&.to_s,
          pointer: pointer.to_s.empty? ? nil : pointer.to_s,
          value: value.to_s,
          spec_digest: spec_digest.to_s.empty? ? nil : spec_digest.to_s,
          note: note.to_s.empty? ? nil : note.to_s
        )
      end

      # An answer is stale when it was recorded for a different specification.
      # An answer without a recorded digest is treated as stale rather than
      # silently trusted.
      def stale?(current_digest)
        return false if current_digest.to_s.empty?

        spec_digest.nil? || spec_digest != current_digest.to_s
      end
    end

    # Reads and writes decisions.lock.yml.
    #
    #   lock = Lockfile.load("decisions.lock.yml")
    #   lock.answer_for(question.id)
    #   lock = lock.merge(question => "minor", spec_digest: compilation.spec_digest)
    #   lock.write("decisions.lock.yml")
    #
    # The written file is deterministic: keys are sorted, scalars are quoted the
    # same way every time and nothing records when the file was produced.
    class Lockfile
      class Error < StandardError; end

      VERSION = 1
      ESCAPES = { "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t" }.freeze
      ESCAPES_PATTERN = /[\\"\n\r\t]/
      HEADER = [
        "# PayCompiler decisions lock: the overrides file.",
        "#",
        "# Questions the compiler could not answer from the specification alone.",
        "# Each key is sha256(diagnostic code + JSON Pointer + subject), truncated,",
        "# so an answer keeps its identity across regeneration.",
        "#",
        "# Every answer belongs to one axis. The axes are general mechanisms, not",
        "# provider-specific settings:",
        "#",
        "#   amount_unit         money.unit.<field>",
        "#                       major or minor units for a provider amount",
        "#   currency_exponent   money.exponent.<currency>",
        "#                       how many decimals a currency the industry",
        "#                       disagrees about is counted in on this API",
        "#   contract_role       role.<create|status|cancel>",
        "#                       which endpoint plays a role of the target",
        "#                       contract when the specification does not say",
        "#   required_if         field.required_if.<Schema>.<field>",
        "#                       when a field is required because a sibling",
        "#                       discriminator has a particular value",
        "#   field_source        field.source.<provider field>",
        "#                       field.source.<query|header|path>.<parameter>",
        "#                       a required request field or parameter the",
        "#                       platform has no source for: configuration",
        "#                       reads it from ENV. A parameter carries the wire",
        "#                       location it travels in, so a body field and a",
        "#                       parameter of the same name stay two decisions",
        "#   signature_encoding  webhook.signature_encoding.<operation>",
        "#                       hex_lower, hex_upper, base64 or base64url",
        "#   signature_algorithm webhook.signature_algorithm.<operation>",
        "#   signature_material  webhook.signature_material.<operation>",
        "#                       which exact bytes a callback signature covers",
        "#   unverified_callback webhook.unverified_callback.<operation>",
        "#                       reject or accept a callback the platform",
        "#                       delivers with no raw body to verify",
        "#   status_mapping      status.<provider status>",
        "#                       which platform state a provider status means",
        "#   direction           direction.<operation>",
        "#                       who calls whom on an endpoint",
        "#",
        "# spec_sha256 records the specification an answer was given for. When the",
        "# specification changes, affected answers are reported as stale instead of",
        "# being applied silently.",
        "#",
        "# Generated and re-read by `paycompiler resolve`; safe to edit by hand."
      ].freeze

      attr_reader :version, :provider, :spec, :spec_digest, :answers, :path, :source_digest

      class << self
        def load(path, required: false)
          location = path.to_s
          status = File.lstat(location)
          unless status.file?
            raise Error, "#{location}: decisions lock must be a regular file"
          end

          flags = File::RDONLY
          flags |= File::NOFOLLOW if File.const_defined?(:NOFOLLOW)
          source = File.open(location, flags) do |handle|
            raise Error, "#{location}: decisions lock must be a regular file" unless handle.stat.file?

            handle.read
          end
          document = YAML.safe_load(
            source,
            permitted_classes: [],
            permitted_symbols: [],
            aliases: false
          )
          if document.nil?
            return new(
              provider: nil,
              spec: nil,
              spec_digest: nil,
              answers: [],
              path: location,
              source_digest: Digest::SHA256.hexdigest(source)
            )
          end
          raise Error, "#{location}: decisions lock must be a mapping" unless document.is_a?(Hash)

          from_document(document, path: location, source_digest: Digest::SHA256.hexdigest(source))
        rescue Errno::ENOENT, Errno::ENOTDIR
          raise Error, "#{location}: decisions lock does not exist" if required

          empty(path: location)
        rescue Errno::ELOOP
          raise Error, "#{location}: decisions lock must be a regular file"
        rescue Psych::Exception => error
          raise Error, "#{location}: #{error.message}"
        end

        def empty(provider: nil, spec: nil, spec_digest: nil, path: nil)
          new(provider: provider, spec: spec, spec_digest: spec_digest, answers: [], path: path)
        end

        def from_document(document, path: nil, source_digest: nil)
          version = document["version"] || VERSION
          raise Error, "unsupported decisions lock version #{version.inspect}" unless version.to_s == VERSION.to_s

          entries = document["answers"] || {}
          raise Error, "answers must be a mapping" unless entries.is_a?(Hash)

          answers = entries.map do |id, entry|
            raise Error, "answer #{id.inspect} must be a mapping" unless entry.is_a?(Hash)

            Answer.new(
              question_id: id,
              code: entry["code"],
              subject: entry["subject"],
              pointer: entry["pointer"],
              value: entry["value"],
              spec_digest: entry["spec_sha256"],
              note: entry["note"]
            )
          end

          new(
            provider: document["provider"],
            spec: document["spec"],
            spec_digest: document["spec_sha256"],
            answers: answers,
            path: path,
            source_digest: source_digest
          )
        rescue ArgumentError => error
          raise Error, "invalid decisions lock: #{error.message}"
        end
      end

      def initialize(provider:, spec:, spec_digest:, answers:, path: nil, version: VERSION, source_digest: nil)
        @version = version.to_i
        @provider = provider.nil? ? nil : provider.to_s
        @spec = spec.nil? ? nil : spec.to_s
        @spec_digest = spec_digest.to_s.empty? ? nil : spec_digest.to_s
        @path = path.nil? ? nil : path.to_s
        @source_digest = source_digest&.to_s&.freeze
        @answers = Array(answers).to_h { |answer| [answer.question_id, answer] }.freeze
        freeze
      end

      def answer_for(question_id)
        @answers[identifier(question_id)]
      end

      # The recorded value, or nil when the answer is missing or stale. Callers
      # that want the stale value anyway ask for the Answer itself.
      def value_for(question_id, spec_digest: @spec_digest)
        answer = answer_for(question_id)
        return nil if answer.nil? || answer.stale?(spec_digest)

        answer.value
      end

      def stale_answers(current_digest = @spec_digest)
        @answers.values.select { |answer| answer.stale?(current_digest) }.sort_by(&:question_id)
      end

      def fresh_answers(current_digest = @spec_digest)
        @answers.values.reject { |answer| answer.stale?(current_digest) }.sort_by(&:question_id)
      end

      def stale?(current_digest = @spec_digest)
        !stale_answers(current_digest).empty?
      end

      def empty?
        @answers.empty?
      end

      def size
        @answers.size
      end

      def to_a
        @answers.keys.sort.map { |id| @answers[id] }
      end

      # Returns a new lock file with the given answers merged in. Accepts
      # Question or id keys, and raw values, hashes or Answer objects.
      def merge(answers, spec_digest: @spec_digest, provider: @provider, spec: @spec)
        digest = spec_digest.to_s.empty? ? nil : spec_digest.to_s
        merged = @answers.dup
        normalize_incoming(answers, digest).each { |answer| merged[answer.question_id] = answer }

        self.class.new(
          provider: provider,
          spec: spec,
          spec_digest: digest,
          answers: merged.values,
          path: @path,
          version: @version
        )
      end

      def write(path = @path)
        destination = path.to_s
        raise Error, "no destination given for the decisions lock" if destination.empty?

        directory = File.dirname(destination)
        FileUtils.mkdir_p(directory) unless directory == "." || File.directory?(directory)
        AtomicFile.write(destination, to_yaml)
        destination
      end

      def to_yaml
        lines = HEADER.dup
        lines << "version: #{@version}"
        lines << "provider: #{scalar(@provider)}"
        lines << "spec: #{scalar(@spec)}"
        lines << "spec_sha256: #{scalar(@spec_digest)}"
        lines << "answers:"
        if @answers.empty?
          lines[-1] = "answers: {}"
        else
          @answers.keys.sort.each do |id|
            answer = @answers[id]
            lines << "  #{scalar(id)}:"
            lines << "    code: #{scalar(answer.code)}"
            lines << "    subject: #{scalar(answer.subject)}"
            lines << "    pointer: #{scalar(answer.pointer)}"
            lines << "    value: #{scalar(answer.value)}"
            lines << "    spec_sha256: #{scalar(answer.spec_digest)}"
            lines << "    note: #{scalar(answer.note)}" if answer.note
          end
        end
        lines.join("\n") << "\n"
      end

      private

      def identifier(question_id)
        question_id.respond_to?(:id) ? question_id.id.to_s : question_id.to_s
      end

      def normalize_incoming(answers, digest)
        case answers
        when Lockfile then answers.to_a
        when Answer then [answers]
        when Hash then answers.map { |key, value| build_answer(key, value, digest) }
        else Array(answers).map { |entry| build_answer(entry, nil, digest) }
        end
      end

      def build_answer(key, value, digest)
        return key if key.is_a?(Answer) && value.nil?

        question = key.respond_to?(:id) && key.respond_to?(:code) ? key : nil
        id = identifier(key)
        existing = @answers[id]

        if value.is_a?(Answer)
          return value
        elsif value.is_a?(Hash)
          return Answer.new(
            question_id: id,
            code: value[:code] || value["code"] || question&.code || existing&.code,
            subject: value[:subject] || value["subject"] || question&.subject || existing&.subject,
            pointer: value[:pointer] || value["pointer"] || question&.pointer || existing&.pointer,
            value: value[:value] || value["value"],
            spec_digest: value[:spec_digest] || value["spec_sha256"] || digest,
            note: value[:note] || value["note"]
          )
        end

        Answer.new(
          question_id: id,
          code: question&.code || existing&.code,
          subject: question&.subject || existing&.subject,
          pointer: question&.pointer || existing&.pointer,
          value: value,
          spec_digest: digest,
          note: existing&.note
        )
      end

      # Every string is emitted double quoted so a pointer starting with '#' or
      # a numeric-looking status can never change meaning on the way back in.
      def scalar(value)
        return "null" if value.nil?
        return value.to_s if value.is_a?(Integer)

        escaped = value.to_s.gsub(ESCAPES_PATTERN) { |char| ESCAPES.fetch(char) }
        "\"#{escaped}\""
      end
    end
  end
end
