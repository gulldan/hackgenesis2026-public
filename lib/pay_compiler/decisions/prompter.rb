# frozen_string_literal: true

require_relative "lockfile"
require_relative "question"
require_relative "spec_excerpt"

module PayCompiler
  module Decisions
    # Walks a list of questions over injectable IO.
    #
    #   session = Prompter.new(input: stdin, output: stdout).call(questions, lockfile: lock)
    #   lock = lock.merge(session.answers, spec_digest: compilation.spec_digest)
    #
    # A question is not a menu. Before it asks anything it shows the fragment of
    # the specification that raised it, what each answer does to the money and
    # the operation, what the compiler already assumes and why, and how much of
    # the queue is left. An operator who has to leave the prompt to find out
    # what they are being asked answers slowly or answers wrong.
    #
    # In non-interactive mode nothing is asked: every question takes its default
    # and the transcript says so. Defaults are deliberately conservative, so a
    # non-interactive run never turns an open money decision into a closed one.
    class Prompter
      MAX_ATTEMPTS = 3
      WIDTH = 76

      # +answers+ maps Question to the chosen value; the other collections
      # explain how each value was obtained.
      Session = Data.define(:answers, :asked, :defaulted, :reused, :stale) do
        def to_h
          answers.each_with_object({}) { |(question, value), output| output[question.id] = value }
        end

        def open
          answers.select { |_question, value| value == "unresolved" }.keys
        end

        # Open decisions that keep the integration from being cleared, as
        # opposed to open decisions that only stay on the record.
        def blocking
          open.select(&:blocking?)
        end
      end

      # +excerpt+ answers "which lines of the specification is this about?".
      # Optional: without it a question still names its pointer.
      def initialize(input: $stdin, output: $stdout, interactive: nil, force: false, excerpt: nil)
        @input = input
        @output = output
        @interactive = interactive.nil? ? tty?(input) : interactive
        @force = force
        @excerpt = excerpt
      end

      def interactive?
        @interactive
      end

      # +lockfile+ supplies previously recorded answers; +spec_digest+ decides
      # which of them are still fresh.
      def call(questions, lockfile: nil, spec_digest: nil)
        list = Array(questions)
        digest = (spec_digest || lockfile&.spec_digest).to_s
        answers = {}
        asked = []
        defaulted = []
        reused = []
        stale = []
        aborted = false

        announce(list)
        list.each_with_index do |question, index|
          recorded = lockfile&.answer_for(question.id)
          if recorded && recorded.stale?(digest)
            stale << recorded
          elsif recorded && question.valid?(recorded.value) && !@force
            answers[question] = recorded.value
            reused << question
            next
          end

          if !interactive? || aborted
            answers[question] = effective_default(question)
            defaulted << question
            report_default(question)
            next
          end

          value = ask(question, index + 1, list, recorded)
          if value.nil?
            aborted = true
            answers[question] = effective_default(question)
            defaulted << question
            report_default(question)
          else
            answers[question] = value
            asked << question
          end
        end

        summarize(answers, stale)
        Session.new(
          answers: answers.freeze,
          asked: asked.freeze,
          defaulted: defaulted.freeze,
          reused: reused.freeze,
          stale: stale.freeze
        )
      end

      private

      attr_reader :input, :output, :excerpt

      def tty?(io)
        io.respond_to?(:tty?) && io.tty?
      end

      def announce(questions)
        return if questions.empty?

        blocking = questions.count(&:blocking?)
        if interactive?
          say("#{questions.length} decision(s) cannot be derived from the specification.")
        else
          say("#{questions.length} decision(s) cannot be derived from the specification; taking defaults (non-interactive).")
        end
        say(
          if blocking.zero?
            "None of them blocks release; they are recorded so the integration stops guessing."
          else
            "#{blocking} of them block release: until each is answered `compile` refuses to clear the integration."
          end
        )
        say("Press Enter to accept the default shown in brackets.") if interactive?
        say("")
      end

      def ask(question, position, list, recorded)
        fallback = effective_default(question)
        say("[#{position}/#{list.length}] #{question.code}  #{question.subject}  #{blocking_label(question)}")
        say("  axis: #{question.axis}")
        say("  pointer: #{question.pointer}") if question.pointer
        say("")
        wrap(question.prompt).each { |line| say("  #{line}") }
        show_fragment(question)
        show_options(question, fallback)
        show_assumption(question)
        say("  previously answered #{recorded.value.inspect} for an older specification (stale)") if recorded
        say("  #{remaining_sentence(list, position)}")

        read_answer(question, fallback)
      end

      def read_answer(question, fallback)
        MAX_ATTEMPTS.times do
          write("  answer [#{fallback}]: ")
          line = read_line
          return nil if line.nil?

          value = line.to_s.strip.empty? ? fallback : question.resolve(line)
          if value
            say("  → #{value}: #{question.option(value)&.description}")
            say("")
            return value
          end

          say("  #{line.strip.inspect} is not one of #{question.values.join(', ')}")
        end

        say("  no valid answer after #{MAX_ATTEMPTS} attempts; keeping the default #{fallback}")
        say("")
        fallback
      end

      def blocking_label(question)
        question.blocking? ? "[blocks release]" : "[does not block release]"
      end

      # The specification is the evidence; without it the operator is being
      # asked to rule on a document they cannot see.
      def show_fragment(question)
        fragment = excerpt&.call(question.pointer)
        return unless fragment

        say("")
        say("  specification #{fragment.location}")
        fragment.lines.each { |line| say("  #{line}") }
      end

      def show_options(question, fallback)
        say("")
        say("  what each answer does:")
        question.options.each_with_index do |option, index|
          marker = option.value == fallback ? "*" : " "
          say("  #{marker}#{index + 1}) #{option.value}")
          wrap(option.description, WIDTH - 6).each { |line| say("        #{line}") }
        end
        say("")
      end

      def show_assumption(question)
        return unless question.assumed?

        wrap("already assumed: #{question.assumption.value}, because #{question.assumption.rationale}")
          .each { |line| say("  #{line}") }
      end

      def remaining_sentence(list, position)
        rest = list.drop(position)
        return "last question." if rest.empty?

        blocking = rest.count(&:blocking?)
        "#{rest.length} question(s) left after this one, #{blocking} of them blocking release."
      end

      def read_line
        return nil unless input.respond_to?(:gets)

        input.gets
      rescue IOError, EOFError
        nil
      end

      # A question the compiler is prepared to answer for itself is recorded at
      # the assumed value rather than left open: writing "unresolved" over an
      # assumption would remove a decision nobody asked to remove.
      def effective_default(question)
        question.assumption&.value || question.default
      end

      def report_default(question)
        origin = question.assumed? ? "assumed" : "default"
        blocking = question.blocking? && effective_default(question) == "unresolved" ? "  [still blocks release]" : ""
        say("  #{question.code} #{question.subject} → #{effective_default(question)} (#{origin})#{blocking}")
      end

      def summarize(answers, stale)
        return if answers.empty?

        say("")
        say("Recorded #{answers.length} decision(s).")
        open = answers.select { |_question, value| value == "unresolved" }
        say("#{open.length} decision(s) stay open; strict compilation keeps refusing them.") unless open.empty?
        blocking = open.keys.select(&:blocking?)
        unless blocking.empty?
          say("#{blocking.length} of them block release: #{blocking.map(&:subject).sort.join(', ')}")
        end
        say("#{stale.length} recorded answer(s) were given for an older specification and were re-asked.") unless stale.empty?
      end

      # Greedy wrap. The consequence of an answer is a sentence, and a sentence
      # that runs off the right edge of the terminal is not read.
      def wrap(text, width = WIDTH)
        text.to_s.split(/\s+/).reject(&:empty?).each_with_object([]) do |word, lines|
          if lines.empty? || lines.last.length + 1 + word.length > width
            lines << word
          else
            lines[-1] = "#{lines.last} #{word}"
          end
        end
      end

      def say(text)
        write("#{text}\n")
      end

      def write(text)
        output.write(text) if output.respond_to?(:write)
      end
    end
  end
end
