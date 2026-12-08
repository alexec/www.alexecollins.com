# A Rouge lexer for TLA+, so that ~~~tla blocks are highlighted.
# Rouge (4.7) has no TLA+ lexer of its own.
require "rouge"

module Rouge
  module Lexers
    class TLA < RegexLexer
      title "TLA+"
      desc "The TLA+ specification language (lamport.azurewebsites.net/tla/tla.html)"
      tag "tla"
      aliases "tlaplus", "tla+"
      filenames "*.tla"

      KEYWORDS = %w(
        ASSUME ASSUMPTION AXIOM CASE CHOOSE CONSTANT CONSTANTS DOMAIN ELSE
        ENABLED EXCEPT EXTENDS IF IN INSTANCE LET LOCAL MODULE OTHER
        SUBSET THEN THEOREM UNCHANGED UNION VARIABLE VARIABLES WITH WF_ SF_
        LAMBDA RECURSIVE
      ).freeze

      CONSTANTS = %w(TRUE FALSE BOOLEAN STRING Nat Int Seq).freeze

      state :root do
        rule %r/\\\*.*$/, Comment::Single
        rule %r/\(\*/, Comment::Multiline, :comment
        rule %r/-{4,}\s*MODULE.*-{4,}/, Keyword::Namespace
        rule %r/={4,}/, Keyword::Namespace
        rule %r/"(\\\\|\\"|[^"])*"/, Str::Double
        rule %r/\d+/, Num::Integer
        # \A \E \in \notin \cup \cap \subseteq \union \intersect \/ /\ ...
        rule %r/\\(A|E|in|notin|cup|cap|subseteq|union|intersect|div|o|X|times|lnot|land|lor|equiv)\b/, Operator::Word
        rule %r(/\\|\\/|=>|<=>|==|~>|->|\|->|<-|\[\]|<>|#|/=|<=|>=|:=|::=|'|~|\.\.|@@|:>), Operator
        rule %r/[\[\]{}()<>,.:;!=+\-*\/%^&|@]/, Punctuation
        rule %r/[A-Za-z_][A-Za-z0-9_]*/ do |m|
          if KEYWORDS.include?(m[0])
            token Keyword
          elsif CONSTANTS.include?(m[0])
            token Keyword::Constant
          else
            token Name
          end
        end
        rule %r/\s+/, Text
      end

      state :comment do
        rule %r/\*\)/, Comment::Multiline, :pop!
        rule %r/[^*]+/, Comment::Multiline
        rule %r/\*/, Comment::Multiline
      end
    end
  end
end
