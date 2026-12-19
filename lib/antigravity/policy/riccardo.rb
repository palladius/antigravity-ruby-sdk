# frozen_string_literal: true

module Antigravity
  class Policy
    # 🧑‍💻 Riccardo's personal developer policy.
    # Maximum productivity, with guards around secrets and destructive operations.
    #
    # Precedence reminder: conditional deny > conditional confirm > conditional allow,
    # so `rm -rf` inside an otherwise-allowed command is still confirmed.
    RICCARDO_SECRET_PATHS = [*SENSITIVE_FILES, '~/.ssh/*', '~/.aws/*', '~/.config/gcloud/*'].freeze
    RICCARDO_DEV_CMDS = %w[agc bundle chezmoi gcloud git grep just kubectl rake rspec rv uv].freeze
    RICCARDO_WRITE_DIRS = %w[docs/* lib/* log/* out/* scratch/* skills/* spec/* tmp/*].freeze

    def self.riccardo
      define do
        # 🔐 Protect sensitive files & credentials (read AND write)
        deny :read_file, when: paths(*RICCARDO_SECRET_PATHS)
        deny :write_file, when: paths(*RICCARDO_SECRET_PATHS)
        deny :run_command, when: cmds(*CATASTROPHIC_CMDS)

        # ⚠️ Confirm destructive commands (fail-closed without an on_confirm handler)
        confirm :run_command, when: cmds('rm -rf', *DESTRUCTIVE_GIT_CMDS)

        # ✅ Common developer tools & read-only ops
        allow :run_command, when: cmds(*RICCARDO_DEV_CMDS, *SAFE_CMDS)
        READONLY_TOOLS.each { |t| allow t }
        allow :write_file, when: paths(*RICCARDO_WRITE_DIRS)

        # 🤔 Anything else: ask
        confirm_all
      end
    end
  end
end
