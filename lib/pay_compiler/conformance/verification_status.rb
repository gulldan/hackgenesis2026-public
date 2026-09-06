# frozen_string_literal: true

module PayCompiler
  module Conformance
    # Stable, machine-readable labels used by every generated human-facing
    # artifact. The local loop checks that artifacts produced from one
    # compilation agree with each other; it is deliberately not described as
    # independent evidence about a provider's real wire behavior.
    module VerificationStatus
      SELF_CONSISTENCY_KIND = "generated_self_consistency_regression"
      SELF_CONSISTENCY_STATUS = "available_not_run"
      INDEPENDENT_PROVIDER_CERTIFICATION = "not_run"
      DISCLAIMER = "The service, mock provider, fixtures, and assertions are generated from the same verified compilation."
    end
  end
end
