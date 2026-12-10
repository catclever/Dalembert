# frozen_string_literal: true

require "json"
require "descartes"
require_relative "../agent" unless defined?(Dalembert::Agent) && Dalembert::Agent.respond_to?(:resolve_cloud_tools)

=begin
================================================================================
Feature: 3-Stage SWE-bench State Machine Workflow (`SweBenchWorkflow`)
Task ID: dynamic_tool_masking_and_swe_bench_workflow_003

1. Problem / Feature Implemented:
   - Single-stage agent loops on complex bug-fixing tasks (such as SWE-bench)
     often suffer from premature code edits before root-cause localization, lack of
     minimal reproduction verification ("Red Light"), and temporal leakage via
     unrestricted GitHub search tools.
   - Implements `Dalembert::Workflows::SweBenchWorkflow` to enforce a strict 3-stage
     state machine (`:locate` -> `:reproduce` -> `:patch_and_verify`) with capability-based
     phase tool masking and full event streaming compatibility (`Descartes::EventEmitter`).

2. Method / Logic Used:
   - `self.classify_tool(tool_class)` categorizes any tool into one of four capability
     buckets (`:cloud_osint`, `:write_local`, `:exec_sandbox`, `:read_local`).
   - `phase_tools_for(stage)` enforces stage-level tool boundaries:
     - Stage 1 (`:locate`): `:read_local` + resolved cloud tools (no write, no exec,
       and GitHub search masked out by default in `swe_bench` mode).
     - Stage 2 (`:reproduce`): `:read_local` + `:exec_sandbox` + resolved cloud tools
       (no write tools).
     - Stage 3 (`:patch_and_verify`): `:read_local` + `:write_local` + `:exec_sandbox` +
       resolved cloud tools.
   - `execute(context, prompt)` runs all three stages sequentially, forwarding
     `:thought`, `:tool_call_start`, and `:tool_call_end` events to workflow subscribers,
     emitting `:phase_change` and `:thought` banners at each transition, persisting
     stage reports in `context` (`:localization_report`, `:reproduction_report`,
     `:patch_report`), and halting early if any stage returns `"Error: ..."`.

3. Caveats & Future Development Considerations:
   - `Descartes::Tool::Base.name(val)` overrides `Module#name` as a 1-argument DSL
     setter (`def self.name(val)`). Never call `tool_class.name` with 0 arguments on a
     `Descartes::Tool::Base` subclass; always use `tool_class.to_s` for the Ruby class
     name and `tool_class.tool_name` for the registered tool name.
   - `Descartes::EventEmitter#emit` inspects `block.arity`: when `block.arity == 1`, it
     calls `block.call(payload)`, whereas optional parameters (`|data = nil|`) have
     `arity == -1` and trigger `block.call(event, payload)`. Always use exact 1-arg
     blocks (`do |data|`) when subscribing to `Descartes::EventEmitter`.
   - When instantiating per-stage `Dalembert::Agent` instances, `cloud_tools: []` is
     passed alongside `tools: phase_tools_for(stage)` because `phase_tools_for(stage)`
     already contains `@resolved_cloud_tools`; this prevents `Dalembert::Agent` from
     re-injecting default cloud tools when `cloud_tools: []` was explicitly configured.
================================================================================
=end

=begin
================================================================================
Feature: Segmented Turn Quota, Unused-Turn Rollover & Graceful Sub-Stage Handoff
Task ID: hub_session_swe_bench_routing_and_budget_005

1. Problem / Feature Implemented:
   - Passing the full `max_turns` budget identically to each of the 3 SWE-bench
     stages allowed Stage 1 (`:locate`) or Stage 2 (`:reproduce`) to exhaust up to 3x
     the intended session budget, or fail fatally when hitting the turn limit despite
     having gathered useful localization/reproduction findings.
   - Additionally, `append_file` and `manage_imports` edge tools were previously
     classified as `:read_local` rather than `:write_local`.

2. Method / Logic Used:
   - Raised `DEFAULT_MAX_TURNS` to `45` and expanded `WRITE_LOCAL_PATTERN` to include
     `append_` and `manage_imports`.
   - Implemented Option A Segmented Turn Quota + Unused-Turn Rollover:
     - Stage 1 (`:locate`): `ceil(total * 0.30)` (clamped to `1..total - 2`, 14 for 45).
     - Stage 2 (`:reproduce`): `ceil(total * 0.25)` (clamped to `1..rem_after_1 - 1`, 12 for 45).
     - Stage 3 (`:patch_and_verify`): receives 100% of remaining unused turns (`[rem_after_1 - reproduce_used, 1].max`).
   - Tracks consumed turns by wrapping `agent.llm.call_with_system` (falling back
     to `tool_turns` or `stage_budget` when mocked without `call_with_system`) and
     captures a bounded 25-entry `stage_trace` of thoughts and tool events.
   - When Stage 1 or Stage 2 returns `MAX_TURNS_EXCEEDED_PREFIX`, synthesizes a
     structured auto-handoff report from `stage_trace` and advances cleanly to the
     next stage; all other `"Error: ..."` responses still halt immediately.

3. Caveats & Future Development Considerations:
   - Do NOT pass keyword arguments (`run_max_turns:`) to `agent.execute(...)`; pass
     per-stage budgets via `max_turns:` in `Dalembert::Agent.new` so 2-argument
     test stubs on `agent.execute` remain compatible.
================================================================================
=end

=begin
================================================================================
Feature: Stage 1-3 Prompt Hardening (Anti-Revert, AST Edit Safety & Hygiene)
Task ID: harden_swe_bench_retry_prompts_and_sandbox_isolation_011

1. Problem / Feature Implemented:
   - Post-baseline 12-repo audit revealed three recurring agent failure modes:
     (a) passing multiline newlines or blocked git subcommands (`git show`,
         `git stash`, `git grep`) to `run_verification`,
     (b) passing class names or ambiguous dunder names (`__init__`, `__getstate__`,
         `__setstate__`, `_setup`) to `replace_symbol` (wiping entire classes or
         replacing the wrong class's method),
     (c) temporarily reverting a working fix in Stage 3 to re-test Red Light or
         running full-repository test sweeps until hitting the 540s timeout.

2. Method / Logic Used:
   - Hardened `stage_system_prompt` across `:locate`, `:reproduce`, and
     `:patch_and_verify` with explicit anti-archaeology, single-line
     `run_verification`, safe `replace_symbol` vs exact-file/surgical edit rules,
     and strict anti-revert / anti-full-sweep immediate early-exit directives.
================================================================================
=end

=begin
================================================================================
Feature: Raise Default Turn Budget (`DEFAULT_MAX_TURNS`: 45 -> 120)
Task ID: upgrade_swebench_turn_budget_and_astropy_eval_015

1. Problem / Feature Implemented:
   - Benchmark failure analysis showed 3 out of 4 failures hit the 45-turn ceiling
     mid-Stage-3 while iteratively fixing regressions (by comparison, official
     mini-SWE-agent defaults to 250 steps).

2. Method / Logic Used:
   - Raised `DEFAULT_MAX_TURNS` from `45` to `120` while keeping `LOCATE_MAX_CAP = 6`
     and `REPRODUCE_MAX_CAP = 5` unchanged so Stage 1 & Stage 2 remain tightly
     capped and all extra budget rolls cleanly into Stage 3 (`:patch_and_verify`,
     receiving ~109-118 turns depending on Stage 1-2 usage).

3. Caveats & Future Development Considerations:
   - Explicit `max_turns:` overrides passed via Hub init frames or CLI still take
     precedence over `DEFAULT_MAX_TURNS`. Pair the 120-turn default with increased
     solver/sandbox timeouts (`720s` agent / `900s` sandbox) in batch runners.
================================================================================
=end

=begin
================================================================================
Feature: Token Telemetry & Layer 3 Dynamic Runtime Guardrails
Task ID: implement_token_telemetry_and_runtime_guardrails_021

1. Problem / Feature Implemented:
   - Previously, `SweBenchWorkflow` lacked token consumption telemetry per stage and
     across the workflow, making cost/token forensics impossible in `Duhem`.
   - Additionally, Stage 3 (`:patch_and_verify`) relied solely on static system
     prompts without runtime intervention when agents thrashed edits on a single
     file, submitted `patch_report` after edits without running a repo test suite,
     stalled without edits, repeatedly triggered security/git-archaeology blocks,
     or approached the wall-clock/turn deadline.

2. Method / Logic Used:
   - Added `guardrails:` config toggle (default `true`, overridable via kwarg,
     Hub `init` payload, or `ENV["DALEMBERT_GUARDRAILS"]`) for clean A/B trials
     while always keeping `token_usage` telemetry active.
   - Instrumented `run_stage_with_tracking`'s outer `call_with_system` wrapper to
     extract `prompt_tokens`, `completion_tokens`, and `total_tokens` from
     `RubyLLM::Response#usage` (or Hash/Struct usage), emit `:token_usage` events,
     and emit parseable `[TOKEN_USAGE] {...}` lines via `:thought` at stage end
     and workflow completion.
   - Added `StageGuardrailState` and 4 runtime guardrails when `@guardrails` is true:
     (A) `EDIT_THRASH_STEPBACK`: masks `:write_local` schemas for 1 turn and
         injects a diagnostic step-back directive after `>= 4` valid edits to a
         single file (ignoring failed validation calls).
     (B) `SIBLING_REGRESSION_GATE`: runs at most ONE bounded verification follow-up
         pass (`<= 12` turns) when Stage 3 submits `patch_report` with edits,
         remaining budget `>= 8`, and no repo test runner executed after the
         latest edit; preserves prior `patch_report` if follow-up hits turn cap.
     (C) `ZERO_EDIT_WATCHDOG` & `POLICY_AND_ANTI_ARCHAEOLOGY`: injects targeted
         runtime directives after `>= 12` zero-edit Stage 3 turns or `>= 2`
         policy rejections / git-archaeology attempts.
     (D) `CONVERGE_AND_SUBMIT`: injects soft-deadline convergence directive when
         Stage 3 has edits and `elapsed >= 540.0s` or `remaining_turns <= 15`
         (on budgets `>= 25`).

3. Caveats & Future Development Considerations:
   - Workflow-specific kwargs (`guardrails`, thresholds, `soft_deadline_secs`,
     `clock_fn`) must be declared explicitly on `SweBenchWorkflow#initialize` so
     they are never leaked into `@extra_kwargs` -> `Dalembert::Agent.new`.
   - `call_with_system` wrapper handles both positional `(sys, msgs, **opts)` and
     keyword `(system_prompt:, conversation_history:, tools:)` call styles without
     mutating caller-owned arrays or injecting empty `**kwargs` hashes.
================================================================================
=end

module Dalembert
  module Workflows
    # Tracks per-stage tool activity, edit history, policy rejections, and
    # Layer 3 dynamic guardrail activation for `SweBenchWorkflow`.
    class StageGuardrailState
      GIT_ARCHAEOLOGY_PATTERN = /\bgit\s+(?:log(?:\s+[^\s]+)*\s+--all|branch\s+-a|fsck|rev-list|reflog|tag)\b/i
      POLICY_REJECTION_PATTERN = /(?:Error:\s*Security policy rejected|is not permitted by policy)/i
      REPO_TEST_RUNNER_PATTERN = /\b(pytest|py\.test|tests\/runtests\.py|manage\.py\s+test|bin\/test|python(?:\d+(?:\.\d+)?)?\s+-m\s+(?:unittest|pytest)|tox)\b/i
      REPO_TEST_TOOL_PATTERN = /\A(pytest|rspec|cargo_test)\z/i

      attr_reader :stage, :stage_budget, :enabled, :started_at, :llm_calls,
                  :zero_edit_turns, :has_edits, :verified_repo_tests_after_latest_edit,
                  :policy_rejections, :git_archaeology_attempts, :file_edit_counts

      def initialize(
        stage:,
        stage_budget:,
        enabled:,
        edit_thrash_threshold:,
        zero_edit_threshold:,
        soft_deadline_secs:,
        converge_remaining_turns:,
        converge_min_budget:,
        clock_fn:,
        started_at: nil,
        initial_has_edits: false
      )
        @stage = stage.to_sym
        @stage_budget = stage_budget.to_i
        @enabled = !!enabled
        @edit_thrash_threshold = edit_thrash_threshold
        @zero_edit_threshold = zero_edit_threshold
        @soft_deadline_secs = soft_deadline_secs
        @converge_remaining_turns = converge_remaining_turns
        @converge_min_budget = converge_min_budget
        @clock_fn = clock_fn
        @started_at = started_at || @clock_fn.call

        @llm_calls = 0
        @zero_edit_turns = 0
        @file_edit_counts = Hash.new(0)
        @thrash_triggered_at_count = Hash.new(0)
        @stepback_turns_remaining = 0
        @stepback_files = []
        @has_edits = !!initial_has_edits
        @verified_repo_tests_after_latest_edit = false
        @policy_rejections = 0
        @git_archaeology_attempts = 0
        @pending_write_calls = []
        @pending_exec_calls = []
        @emitted_activations = {}
      end

      def edited_files
        @file_edit_counts.keys
      end

      def on_tool_call_start(data)
        return unless data.is_a?(Hash)

        tool_name = extract_event_tool_name(data)
        args = parse_tool_args(data[:arguments] || data["arguments"] || data[:args] || data["args"])
        raw_args = data[:arguments] || data["arguments"] || data[:args] || data["args"]
        call_id = data[:call_id] || data["call_id"] || data[:id] || data["id"]

        cmd_str = extract_command_string(args, raw_args)
        if cmd_str && GIT_ARCHAEOLOGY_PATTERN.match?(cmd_str)
          @git_archaeology_attempts += 1
        end

        if @stage == :patch_and_verify && write_local_tool_name?(tool_name)
          norm_path = normalize_target_path(args)
          @pending_write_calls << {
            tool: tool_name.downcase,
            path: norm_path || "__unknown_file__",
            call_id: call_id
          }
        elsif (@stage == :patch_and_verify || @stage == :reproduce) && exec_sandbox_tool_name?(tool_name)
          is_repo_test = repo_test_command?(tool_name, cmd_str)
          @pending_exec_calls << {
            tool: tool_name.downcase,
            is_repo_test: is_repo_test,
            call_id: call_id
          }
        end
      end

      def on_tool_call_end(data)
        return unless data.is_a?(Hash)

        tool_name = extract_event_tool_name(data)
        call_id = data[:call_id] || data["call_id"] || data[:id] || data["id"]
        result_str = extract_tool_result_string(data)

        if result_str && POLICY_REJECTION_PATTERN.match?(result_str)
          @policy_rejections += 1
        end

        if @stage == :patch_and_verify && !@pending_write_calls.empty? && write_local_tool_name?(tool_name)
          entry = pop_pending_call(@pending_write_calls, tool_name.downcase, call_id)
          if entry && !tool_error_result?(data, result_str)
            commit_successful_edit(entry[:path])
          end
        elsif (@stage == :patch_and_verify || @stage == :reproduce) && !@pending_exec_calls.empty? && exec_sandbox_tool_name?(tool_name)
          entry = pop_pending_call(@pending_exec_calls, tool_name.downcase, call_id)
          if entry && entry[:is_repo_test] && !security_or_tool_error?(data, result_str)
            @verified_repo_tests_after_latest_edit = true
          end
        end
      end

      def flush_pending_calls!
        while (entry = @pending_write_calls.shift)
          commit_successful_edit(entry[:path])
        end
        while (exec_entry = @pending_exec_calls.shift)
          @verified_repo_tests_after_latest_edit = true if exec_entry[:is_repo_test]
        end
      end

      def prepare_llm_turn
        flush_pending_calls!

        remaining_turns = [@stage_budget - @llm_calls, 0].max
        @llm_calls += 1

        if @stage == :patch_and_verify && !@has_edits
          @zero_edit_turns += 1
        end

        return { directives: [], mask_write_tools: false, newly_activated: [] } unless @enabled

        directives = []
        mask_write_tools = false
        newly_activated = []

        if @stage == :patch_and_verify && @stepback_turns_remaining > 0
          @stepback_turns_remaining -= 1
          mask_write_tools = true
          files_label = @stepback_files.empty? ? "target file" : @stepback_files.join(", ")
          @stepback_files.clear
          directives << edit_thrash_directive(files_label)
          newly_activated << [
            :edit_thrash_stepback,
            "[RUNTIME GUARDRAIL: EDIT_THRASH_STEPBACK] Write tools paused for 1 turn after >= #{@edit_thrash_threshold} edits to #{files_label}."
          ]
        end

        if @stage == :patch_and_verify && !@has_edits && @zero_edit_turns >= @zero_edit_threshold
          directives << zero_edit_directive(@zero_edit_turns)
          unless @emitted_activations[:zero_edit_watchdog]
            @emitted_activations[:zero_edit_watchdog] = true
            newly_activated << [
              :zero_edit_watchdog,
              "[RUNTIME GUARDRAIL: ZERO_EDIT_WATCHDOG] Triggered after #{@zero_edit_turns} Stage 3 turns without edits."
            ]
          end
        end

        if (@stage == :patch_and_verify || @stage == :reproduce) &&
           (@policy_rejections >= 2 || @git_archaeology_attempts >= 2)
          directives << policy_anti_archaeology_directive(@stage)
          unless @emitted_activations[:policy_anti_archaeology]
            @emitted_activations[:policy_anti_archaeology] = true
            newly_activated << [
              :policy_anti_archaeology,
              "[RUNTIME GUARDRAIL: POLICY_AND_ANTI_ARCHAEOLOGY] Triggered (policy_rejections=#{@policy_rejections}, git_archaeology=#{@git_archaeology_attempts})."
            ]
          end
        end

        if @stage == :patch_and_verify && @has_edits
          elapsed = (@clock_fn.call - @started_at).to_f
          low_budget = (@stage_budget >= @converge_min_budget && remaining_turns <= @converge_remaining_turns)
          if elapsed >= @soft_deadline_secs || low_budget
            directives << soft_deadline_directive(elapsed, remaining_turns)
            unless @emitted_activations[:converge_and_submit]
              @emitted_activations[:converge_and_submit] = true
              newly_activated << [
                :converge_and_submit,
                "[RUNTIME GUARDRAIL: CONVERGE_AND_SUBMIT] Triggered (elapsed=#{elapsed.round(1)}s, remaining_turns=#{remaining_turns})."
              ]
            end
          end
        end

        { directives: directives, mask_write_tools: mask_write_tools, newly_activated: newly_activated }
      end

      def finalize!
        flush_pending_calls!
      end

      private

      def commit_successful_edit(path)
        @has_edits = true
        @zero_edit_turns = 0
        @verified_repo_tests_after_latest_edit = false

        key = path || "__unknown_file__"
        @file_edit_counts[key] += 1
        count = @file_edit_counts[key]
        last_triggered = @thrash_triggered_at_count[key]

        if @enabled && @stage == :patch_and_verify &&
           count >= @edit_thrash_threshold &&
           (last_triggered.zero? || count >= last_triggered + @edit_thrash_threshold)
          @thrash_triggered_at_count[key] = count
          @stepback_turns_remaining = 1
          @stepback_files << key unless @stepback_files.include?(key)
        end
      end

      def extract_event_tool_name(data)
        (data[:tool] || data["tool"] || data[:name] || data["name"]).to_s.strip
      end

      def parse_tool_args(raw_args)
        case raw_args
        when Hash
          raw_args
        when String
          begin
            defined?(LLMJSON) ? LLMJSON.parse(raw_args) : JSON.parse(raw_args)
          rescue StandardError
            nil
          end
        end
      end

      def extract_command_string(args, raw_args)
        if args.is_a?(Hash)
          cmd = args["command"] || args[:command] ||
                args["cmd"] || args[:cmd] ||
                args["script"] || args[:script] ||
                args["code"] || args[:code]
          return cmd.to_s unless cmd.nil?
        end
        raw_args.is_a?(String) ? raw_args : nil
      end

      def normalize_target_path(args)
        return nil unless args.is_a?(Hash)

        raw = args["path"] || args[:path] ||
              args["file"] || args[:file] ||
              args["target_file"] || args[:target_file] ||
              args["file_path"] || args[:file_path] ||
              args["filename"] || args[:filename]
        return nil if raw.nil?

        cleaned = raw.to_s.strip.gsub(%r{/+}, "/").sub(%r{\A\./+}, "")
        cleaned.empty? ? nil : cleaned
      end

      def extract_tool_result_string(data)
        raw = data[:result] || data["result"] || data[:output] || data["output"] || data[:error] || data["error"]
        raw.nil? ? nil : raw.to_s
      end

      def pop_pending_call(queue, tool_downcased, call_id)
        idx = if call_id
                queue.index { |item| item[:call_id] == call_id }
              end
        idx ||= queue.index { |item| item[:tool] == tool_downcased }
        idx ? queue.delete_at(idx) : nil
      end

      def tool_error_result?(data, result_str)
        return true if data[:error] || data["error"]
        return false if result_str.nil?

        result_str.strip.start_with?("Error:")
      end

      def security_or_tool_error?(data, result_str)
        return false if result_str.nil? && !data[:error] && !data["error"]

        str = result_str.to_s.strip
        str.match?(/\AError:\s*(Security|Tool|Unknown tool)/i)
      end

      def write_local_tool_name?(tool_name)
        Dalembert::Workflows::SweBenchWorkflow.write_local_tool_name?(tool_name)
      end

      def exec_sandbox_tool_name?(tool_name)
        Dalembert::Workflows::SweBenchWorkflow.exec_sandbox_tool_name?(tool_name)
      end

      def repo_test_command?(tool_name, cmd_str)
        return true if REPO_TEST_TOOL_PATTERN.match?(tool_name.to_s)
        return false if cmd_str.nil? || cmd_str.strip.empty?

        REPO_TEST_RUNNER_PATTERN.match?(cmd_str)
      end

      def edit_thrash_directive(files_label)
        <<~DIRECTIVE.strip
          [RUNTIME GUARDRAIL: EDIT_THRASH_STEPBACK]
          You have edited #{files_label} >= #{@edit_thrash_threshold} times in this stage. Write tools are temporarily paused for this turn.
          STOP making repeated edits. Run `git diff` / `read_file` to inspect the current diff and diagnose the exact root cause before making any further edits.
        DIRECTIVE
      end

      def zero_edit_directive(turns)
        <<~DIRECTIVE.strip
          [RUNTIME GUARDRAIL: ZERO_EDIT_WATCHDOG]
          You have completed #{turns} turns in Stage 3 without applying any file edit.
          Stop over-inspecting and immediately apply a minimal candidate patch using `edit_file` (or `write_file`), then run targeted verification.
        DIRECTIVE
      end

      def policy_anti_archaeology_directive(stage)
        alternatives = if stage == :patch_and_verify
                         "`write_file` / `edit_file` for file edits, and single-line `python -c \"...\"` or `pytest <path>` via `run_verification`."
                       else
                         "single-line `python -c \"...\"` or `pytest <path>` via `run_verification`."
                       end

        <<~DIRECTIVE.strip
          [RUNTIME GUARDRAIL: POLICY_AND_ANTI_ARCHAEOLOGY]
          Git history is stripped and blocked (`git log --all`, `git branch -a`, `git fsck`, `git rev-list`, `git reflog`, `git tag` are forbidden). Shell `>` redirection, `mkdir`, and `cd` outside the workspace are rejected by security policy.
          Use compliant alternatives: #{alternatives}
        DIRECTIVE
      end

      def soft_deadline_directive(elapsed, remaining_turns)
        <<~DIRECTIVE.strip
          [RUNTIME GUARDRAIL: CONVERGE_AND_SUBMIT]
          Stage 3 is approaching its deadline (elapsed=#{elapsed.round(1)}s, remaining_turns=#{remaining_turns}).
          Stop creating scratch scripts, delete any temporary reproduction scripts, verify `git status` and `git diff`, run the core targeted test once, and call `send_message(key: "patch_report", value: "...")` immediately.
        DIRECTIVE
      end
    end

    class SweBenchWorkflow
      include Descartes::EventEmitter if defined?(Descartes::EventEmitter)

      STAGES = %i[locate reproduce patch_and_verify].freeze
      DEFAULT_MAX_TURNS = 120
      LOCATE_MAX_CAP = 6
      REPRODUCE_MAX_CAP = 5
      MAX_TURNS_EXCEEDED_PREFIX = "Error: Agent exceeded maximum allowed reasoning turns"
      STAGE_TRACE_LIMIT = 25

      DEFAULT_EDIT_THRASH_THRESHOLD = 4
      DEFAULT_ZERO_EDIT_THRESHOLD = 12
      DEFAULT_SOFT_DEADLINE_SECS = 540.0
      DEFAULT_CONVERGE_REMAINING_TURNS = 15
      DEFAULT_CONVERGE_MIN_BUDGET = 25
      SIBLING_GATE_MAX_TURNS = 12
      SIBLING_GATE_MIN_REMAINING = 8

      WRITE_LOCAL_PATTERN = /\A(write_|append_|edit_|replace_|manage_imports|apply_patch|patch|ast_replace|create_file|delete_file|modify_|str_replace)/i
      EXEC_SANDBOX_PATTERN = /\A(bash|sh|shell|run_|exec|execute|test|pytest|rspec|cargo)/i

      attr_reader :profile_name, :model, :tools, :cloud_tools, :disabled_tools,
                  :system_prompt, :max_turns, :logger, :resolved_cloud_tools,
                  :extra_kwargs, :guardrails, :last_token_usage

      class << self
        # Classifies a tool class or object into one of four capability buckets:
        # :cloud_osint, :write_local, :exec_sandbox, or :read_local.
        #
        # @param tool_class [Class, Object]
        # @return [Symbol]
        def classify_tool(tool_class)
          return :cloud_osint if cloud_osint_tool?(tool_class)

          tool_name = extract_tool_name(tool_class)

          if write_local_tool_name?(tool_name)
            :write_local
          elsif exec_sandbox_tool_name?(tool_name)
            :exec_sandbox
          else
            :read_local
          end
        end

        def write_local_tool_name?(tool_name)
          name_str = tool_name.to_s
          !cloud_osint_name?(name_str) && name_str.match?(WRITE_LOCAL_PATTERN)
        end

        def exec_sandbox_tool_name?(tool_name)
          name_str = tool_name.to_s
          !cloud_osint_name?(name_str) && !write_local_tool_name?(name_str) && name_str.match?(EXEC_SANDBOX_PATTERN)
        end

        def extract_tool_name(tool_class)
          if tool_class.respond_to?(:tool_name) && tool_class.tool_name
            tool_class.tool_name.to_s
          else
            tool_class.to_s
          end
        end

        private

        def cloud_osint_name?(name_str)
          t_name = name_str.strip.downcase
          defined?(Dalembert::Agent::CLOUD_TOOL_MAP) && Dalembert::Agent::CLOUD_TOOL_MAP.key?(t_name)
        end

        def cloud_osint_tool?(tool_class)
          return true if defined?(Dalembert::Agent::ALL_CLOUD_TOOLS) && Dalembert::Agent::ALL_CLOUD_TOOLS.include?(tool_class)
          return true if tool_class.is_a?(Module) && tool_class.to_s.start_with?("Dalembert::Tools::")

          cloud_osint_name?(extract_tool_name(tool_class))
        end
      end

      def initialize(
        profile_name: "default",
        model: nil,
        tools: [],
        cloud_tools: nil,
        disabled_tools: nil,
        system_prompt: nil,
        max_turns: DEFAULT_MAX_TURNS,
        logger: nil,
        guardrails: nil,
        edit_thrash_threshold: nil,
        zero_edit_threshold: nil,
        soft_deadline_secs: nil,
        sibling_gate_max_turns: nil,
        sibling_gate_min_remaining: nil,
        clock_fn: nil,
        **kwargs
      )
        @profile_name = profile_name
        @model = model
        @cloud_tools = cloud_tools
        @disabled_tools = disabled_tools
        @system_prompt = system_prompt
        @max_turns = max_turns.nil? ? DEFAULT_MAX_TURNS : max_turns
        @logger = logger
        @extra_kwargs = kwargs
        @listeners ||= Hash.new { |h, k| h[k] = [] }

        @guardrails = resolve_boolean_option(guardrails, ENV["DALEMBERT_GUARDRAILS"], default: true)
        @edit_thrash_threshold = resolve_positive_int_option(
          edit_thrash_threshold, ENV["DALEMBERT_EDIT_THRASH_THRESHOLD"], default: DEFAULT_EDIT_THRASH_THRESHOLD
        )
        @zero_edit_threshold = resolve_positive_int_option(
          zero_edit_threshold, ENV["DALEMBERT_ZERO_EDIT_THRESHOLD"], default: DEFAULT_ZERO_EDIT_THRESHOLD
        )
        @soft_deadline_secs = resolve_positive_float_option(
          soft_deadline_secs, ENV["DALEMBERT_SOFT_DEADLINE_SECS"], default: DEFAULT_SOFT_DEADLINE_SECS
        )
        @sibling_gate_max_turns = resolve_positive_int_option(
          sibling_gate_max_turns, nil, default: SIBLING_GATE_MAX_TURNS
        )
        @sibling_gate_min_remaining = resolve_positive_int_option(
          sibling_gate_min_remaining, nil, default: SIBLING_GATE_MIN_REMAINING
        )
        @clock_fn = clock_fn || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        @last_token_usage = nil

        @resolved_cloud_tools = Dalembert::Agent.resolve_cloud_tools(
          cloud_tools: cloud_tools,
          disabled_tools: disabled_tools,
          mode: "swe_bench"
        )

        disabled_names = Array(disabled_tools).map { |t| t.to_s.strip.downcase }
        disabled_classes = Array(disabled_tools).filter_map do |t|
          t.is_a?(Class) ? t : Dalembert::Agent::CLOUD_TOOL_MAP[t.to_s.strip.downcase]
        end

        @tools = Array(tools).reject do |t|
          t_name = self.class.extract_tool_name(t).strip.downcase
          disabled_names.include?(t_name) || disabled_classes.include?(t)
        end
      end

      # Fallback event subscription if Descartes::EventEmitter is not present in minimal test stubs
      unless method_defined?(:on)
        def on(event, &block)
          @listeners ||= Hash.new { |h, k| h[k] = [] }
          @listeners[event.to_sym] << block if block
          self
        end
      end

      unless method_defined?(:emit)
        def emit(event, payload = nil)
          @listeners ||= Hash.new { |h, k| h[k] = [] }
          @listeners[event.to_sym].each do |block|
            if block.arity.zero?
              block.call
            elsif block.arity == 1
              block.call(payload)
            else
              block.call(event, payload)
            end
          end
        end
      end

      # Returns the allowed tools for a specific stage in the 3-stage SWE-bench state machine.
      #
      # @param stage [Symbol, String] :locate, :reproduce, or :patch_and_verify
      # @return [Array<Class>]
      def phase_tools_for(stage)
        stage_sym = stage.to_sym

        read_local_tools   = @tools.select { |t| self.class.classify_tool(t) == :read_local }
        exec_sandbox_tools = @tools.select { |t| self.class.classify_tool(t) == :exec_sandbox }
        write_local_tools  = @tools.select { |t| self.class.classify_tool(t) == :write_local }

        case stage_sym
        when :locate
          (read_local_tools + @resolved_cloud_tools).uniq
        when :reproduce
          (read_local_tools + exec_sandbox_tools + @resolved_cloud_tools).uniq
        when :patch_and_verify
          (read_local_tools + write_local_tools + exec_sandbox_tools + @resolved_cloud_tools).uniq
        else
          raise ArgumentError, "Unknown SWE-bench workflow stage: #{stage}"
        end
      end

      # Executes the 3-stage SWE-bench workflow (:locate -> :reproduce -> :patch_and_verify)
      # using segmented turn quotas, unused-turn rollover, token telemetry, and Layer 3 guardrails.
      #
      # @param context [Descartes::Context] Execution context
      # @param prompt [String] Issue description / task prompt
      # @return [String] Final patch and verification report, or early error string
      def execute(context, prompt)
        workflow_started_at = @clock_fn.call
        total_budget = (@max_turns.to_i > 0 ? [@max_turns.to_i, 3].max : DEFAULT_MAX_TURNS)
        workflow_usage = fresh_token_usage_bucket

        # Stage 1: :locate (Bug Localization Funnel)
        locate_budget = [[(total_budget * 0.20).ceil, 1].max, LOCATE_MAX_CAP, total_budget - 2].min
        emit_stage_banner(:locate, "Phase 1/3 [:locate] — Bug Localization Funnel (Read-Only Inspection)")
        stage1_usage = fresh_token_usage_bucket
        res1, locate_used, trace1, submitted1, _state1 = run_stage_with_tracking(
          :locate,
          locate_budget,
          context,
          build_locate_prompt(prompt),
          token_usage: stage1_usage
        )
        accumulate_token_usage!(workflow_usage, stage1_usage)
        emit_stage_token_usage(:locate, stage1_usage)

        res1 = unwrap_stage_result(res1, context, submitted1)
        if max_turns_exceeded?(res1)
          res1 = synthesize_auto_handoff(:locate, locate_budget, trace1)
          emit(:thought, "\n[SWE-bench Workflow] Stage :locate reached #{locate_budget}-turn cap; advancing with auto-handoff.\n")
          context.set(:localization_report, res1) if context.respond_to?(:set)
        elsif error_response?(res1)
          context.set(:localization_report, res1) if context.respond_to?(:set)
          emit_workflow_token_usage(workflow_usage, workflow_started_at)
          return res1
        else
          context.set(:localization_report, res1) if context.respond_to?(:set)
        end

        # Stage 2: :reproduce (Minimal Reproduction Verification — Red Light)
        rem_after_1 = [total_budget - locate_used, 2].max
        reproduce_budget = [[(total_budget * 0.15).ceil, 1].max, REPRODUCE_MAX_CAP, rem_after_1 - 1].min
        emit_stage_banner(:reproduce, "Phase 2/3 [:reproduce] — Minimal Reproduction Verification (Red Light)")
        stage2_usage = fresh_token_usage_bucket
        res2, reproduce_used, trace2, submitted2, _state2 = run_stage_with_tracking(
          :reproduce,
          reproduce_budget,
          context,
          build_reproduce_prompt(prompt, res1),
          token_usage: stage2_usage
        )
        accumulate_token_usage!(workflow_usage, stage2_usage)
        emit_stage_token_usage(:reproduce, stage2_usage)

        res2 = unwrap_stage_result(res2, context, submitted2)
        if max_turns_exceeded?(res2)
          res2 = synthesize_auto_handoff(:reproduce, reproduce_budget, trace2)
          emit(:thought, "\n[SWE-bench Workflow] Stage :reproduce reached #{reproduce_budget}-turn cap; advancing with auto-handoff.\n")
          context.set(:reproduction_report, res2) if context.respond_to?(:set)
        elsif error_response?(res2)
          context.set(:reproduction_report, res2) if context.respond_to?(:set)
          emit_workflow_token_usage(workflow_usage, workflow_started_at)
          return res2
        else
          context.set(:reproduction_report, res2) if context.respond_to?(:set)
        end

        # Stage 3: :patch_and_verify (Surgical Patch & Regression Gate — Green Light)
        patch_budget = [rem_after_1 - reproduce_used, 1].max
        emit_stage_banner(:patch_and_verify, "Phase 3/3 [:patch_and_verify] — Surgical Patch & Regression Gate (Green Light)")
        stage3_usage = fresh_token_usage_bucket
        res3, patch_used, _trace3, submitted3, state3 = run_stage_with_tracking(
          :patch_and_verify,
          patch_budget,
          context,
          build_patch_and_verify_prompt(prompt, res1, res2),
          token_usage: stage3_usage
        )
        res3 = unwrap_stage_result(res3, context, submitted3)
        context.set(:patch_report, res3) if context.respond_to?(:set)

        # Layer 3 Guardrail B: Sibling Regression Gate (at most 1 bounded follow-up pass per workflow)
        remaining_after_stage3 = [patch_budget - patch_used, 0].max
        if sibling_regression_gate_triggered?(res3, state3, remaining_after_stage3)
          followup_budget = [remaining_after_stage3, @sibling_gate_max_turns].min
          emit(
            :thought,
            "\n[RUNTIME GUARDRAIL: SIBLING_REGRESSION_GATE] Edits applied without a post-edit repository test run; " \
            "running bounded verification follow-up (up to #{followup_budget} turns).\n"
          )

          followup_prompt = build_sibling_regression_followup_prompt(
            prompt, res1, res2, res3, state3.edited_files
          )
          res3_followup, _fu_used, _fu_trace, submitted_fu, _fu_state = run_stage_with_tracking(
            :patch_and_verify,
            followup_budget,
            context,
            followup_prompt,
            token_usage: stage3_usage,
            started_at: state3.started_at,
            initial_has_edits: true
          )
          res3_followup = unwrap_stage_result(res3_followup, context, submitted_fu)

          if valid_followup_patch_report?(res3_followup)
            res3 = res3_followup
          else
            emit(
              :thought,
              "\n[RUNTIME GUARDRAIL: SIBLING_REGRESSION_GATE] Follow-up ended without a new patch_report; " \
              "preserving prior valid patch_report.\n"
            )
          end
          context.set(:patch_report, res3) if context.respond_to?(:set)
        end

        accumulate_token_usage!(workflow_usage, stage3_usage)
        emit_stage_token_usage(:patch_and_verify, stage3_usage)
        emit_workflow_token_usage(workflow_usage, workflow_started_at)

        res3
      end

      private

      def resolve_boolean_option(explicit_val, env_val, default:)
        raw = explicit_val.nil? ? env_val : explicit_val
        return default if raw.nil?
        return true if raw == true
        return false if raw == false

        str = raw.to_s.strip.downcase
        return default if str.empty?
        return false if %w[false 0 off no disabled].include?(str)
        return true if %w[true 1 on yes enabled].include?(str)

        default
      end

      def resolve_positive_int_option(explicit_val, env_val, default:)
        raw = explicit_val.nil? ? env_val : explicit_val
        return default if raw.nil? || raw.to_s.strip.empty?

        parsed = raw.to_i
        parsed > 0 ? parsed : default
      end

      def resolve_positive_float_option(explicit_val, env_val, default:)
        raw = explicit_val.nil? ? env_val : explicit_val
        return default if raw.nil? || raw.to_s.strip.empty?

        parsed = raw.to_f
        parsed > 0.0 ? parsed : default
      end

      def fresh_token_usage_bucket
        {
          llm_calls: 0,
          reported_calls: 0,
          prompt_tokens: 0,
          completion_tokens: 0,
          total_tokens: 0
        }
      end

      def accumulate_token_usage!(target, addition)
        target[:llm_calls] += addition[:llm_calls]
        target[:reported_calls] += addition[:reported_calls]
        target[:prompt_tokens] += addition[:prompt_tokens]
        target[:completion_tokens] += addition[:completion_tokens]
        target[:total_tokens] += addition[:total_tokens]
        target
      end

      def emit_stage_token_usage(stage, stats, scope: "stage")
        payload = {
          scope: scope,
          stage: stage.to_s,
          llm_calls: stats[:llm_calls],
          reported_calls: stats[:reported_calls],
          prompt_tokens: stats[:prompt_tokens],
          completion_tokens: stats[:completion_tokens],
          total_tokens: stats[:total_tokens]
        }
        emit(:token_usage, payload)
        emit(:thought, "\n[TOKEN_USAGE] #{JSON.generate(payload)}\n")
      end

      def emit_workflow_token_usage(stats, started_at)
        elapsed_sec = [(@clock_fn.call - started_at).to_f, 0.0].max.round(3)
        payload = {
          scope: "workflow",
          guardrails: @guardrails,
          llm_calls: stats[:llm_calls],
          reported_calls: stats[:reported_calls],
          prompt_tokens: stats[:prompt_tokens],
          completion_tokens: stats[:completion_tokens],
          total_tokens: stats[:total_tokens],
          elapsed_sec: elapsed_sec
        }
        @last_token_usage = payload
        emit(:token_usage, payload)
        emit(:thought, "\n[TOKEN_USAGE] #{JSON.generate(payload)}\n")
      end

      def sibling_regression_gate_triggered?(res3, state3, remaining_after_stage3)
        return false unless @guardrails
        return false if error_response?(res3) || max_turns_exceeded?(res3)
        return false unless state3.has_edits
        return false if state3.verified_repo_tests_after_latest_edit
        return false if @soft_deadline_secs.to_f > 0.0 && (@clock_fn.call - state3.started_at).to_f >= @soft_deadline_secs

        remaining_after_stage3 >= @sibling_gate_min_remaining
      end

      def valid_followup_patch_report?(report)
        str = report.to_s.strip
        !str.empty? && !error_response?(str) && !max_turns_exceeded?(str)
      end

      def emit_stage_banner(stage, message)
        emit(:phase_change, stage)
        emit(:thought, "\n=== [SWE-bench Workflow] #{message} ===\n")
      end

      def build_stage_agent(stage, stage_max_turns: @max_turns)
        effective_max_turns = stage_max_turns.to_i > 0 ? stage_max_turns.to_i : @max_turns
        stage_tools = phase_tools_for(stage)
        agent = Dalembert::Agent.new(
          name: :"swe_bench_#{stage}",
          profile_name: @profile_name,
          model: @model,
          tools: stage_tools,
          cloud_tools: [],
          disabled_tools: @disabled_tools,
          mode: "swe_bench",
          system_prompt: stage_system_prompt(stage, effective_max_turns),
          max_turns: effective_max_turns,
          logger: @logger,
          **@extra_kwargs
        )

        %i[thought tool_call_start tool_call_end].each do |event_type|
          next unless agent.respond_to?(:on)

          agent.on(event_type) do |data|
            emit(event_type, data)
          end
        end

        agent
      end

      def run_stage_with_tracking(
        stage,
        stage_budget,
        context,
        stage_prompt,
        token_usage: fresh_token_usage_bucket,
        started_at: nil,
        initial_has_edits: false
      )
        agent = build_stage_agent(stage, stage_max_turns: stage_budget)

        llm_calls = 0
        tool_turns = 0
        stage_trace = []
        last_submitted_value = nil

        guardrail_state = StageGuardrailState.new(
          stage: stage,
          stage_budget: stage_budget,
          enabled: @guardrails,
          edit_thrash_threshold: @edit_thrash_threshold,
          zero_edit_threshold: @zero_edit_threshold,
          soft_deadline_secs: @soft_deadline_secs,
          converge_remaining_turns: DEFAULT_CONVERGE_REMAINING_TURNS,
          converge_min_budget: DEFAULT_CONVERGE_MIN_BUDGET,
          clock_fn: @clock_fn,
          started_at: started_at,
          initial_has_edits: initial_has_edits
        )

        workflow_ref = self
        llm = agent.respond_to?(:llm) ? agent.llm : nil
        if llm && llm.respond_to?(:call_with_system) && !llm.frozen?
          turn_hook = lambda do |args, kwargs, orig_call, block|
            llm_calls += 1
            token_usage[:llm_calls] += 1

            decision = guardrail_state.prepare_llm_turn
            decision[:newly_activated].each do |(_key, banner)|
              workflow_ref.emit(:thought, "\n#{banner}\n")
            end

            mod_args, mod_kwargs = workflow_ref.send(:apply_guardrail_turn_modifications, args, kwargs, decision)

            response = if mod_kwargs.empty?
                         orig_call.call(*mod_args, &block)
                       else
                         orig_call.call(*mod_args, **mod_kwargs, &block)
                       end

            usage = workflow_ref.send(:extract_token_usage, response)
            if usage
              token_usage[:reported_calls] += 1
              token_usage[:prompt_tokens] += usage[:prompt_tokens]
              token_usage[:completion_tokens] += usage[:completion_tokens]
              token_usage[:total_tokens] += usage[:total_tokens]
            end

            if stage == :patch_and_verify && token_usage[:reported_calls].positive? && (llm_calls % 5).zero?
              workflow_ref.send(:emit_stage_token_usage, stage, token_usage, scope: "heartbeat")
            end

            response
          end
          llm.instance_variable_set(:@_dalembert_stage_turn_hook, turn_hook)

          unless llm.instance_variable_defined?(:@_dalembert_call_wrapped)
            orig_call = begin
              llm.method(:call_with_system)
            rescue NameError
              nil
            end

            if orig_call
              llm.instance_variable_set(:@_dalembert_call_wrapped, true)
              llm.define_singleton_method(:call_with_system) do |*args, **kwargs, &block|
                hook = instance_variable_get(:@_dalembert_stage_turn_hook)
                if hook
                  hook.call(args, kwargs, orig_call, block)
                elsif kwargs.empty?
                  orig_call.call(*args, &block)
                else
                  orig_call.call(*args, **kwargs, &block)
                end
              end
            end
          end
        end

        if agent.respond_to?(:on)
          agent.on(:thought) do |data|
            record_stage_thought(stage_trace, data)
          end
          agent.on(:tool_call_start) do |data|
            tool_turns += 1
            captured_val = extract_send_message_value(data)
            last_submitted_value = captured_val unless captured_val.nil?
            guardrail_state.on_tool_call_start(data)
            record_stage_tool_start(stage_trace, data)
          end
          agent.on(:tool_call_end) do |data|
            guardrail_state.on_tool_call_end(data)
            record_stage_tool_end(stage_trace, data)
          end
        end

        res = agent.execute(context, stage_prompt)
        guardrail_state.finalize!

        used = if llm_calls > 0
                 [llm_calls, stage_budget].min
               elsif max_turns_exceeded?(res)
                 stage_budget
               else
                 [[tool_turns, 1].max, stage_budget].min
               end

        [res, used, stage_trace, last_submitted_value, guardrail_state]
      end

      def apply_guardrail_turn_modifications(args, kwargs, decision)
        directives = decision[:directives]
        mask_write_tools = decision[:mask_write_tools]
        return [args, kwargs] if directives.empty? && !mask_write_tools

        mod_args = args.dup
        mod_kwargs = kwargs.dup

        unless directives.empty?
          directive_block = directives.join("\n\n")
          if mod_kwargs.key?(:system_prompt)
            mod_kwargs[:system_prompt] = append_guardrail_directives(mod_kwargs[:system_prompt], directive_block)
          elsif mod_kwargs.key?(:system)
            mod_kwargs[:system] = append_guardrail_directives(mod_kwargs[:system], directive_block)
          elsif !mod_args.empty? && (mod_args[0].is_a?(String) || mod_args[0].nil?)
            mod_args[0] = append_guardrail_directives(mod_args[0], directive_block)
          else
            mod_kwargs[:system_prompt] = directive_block
          end
        end

        if mask_write_tools
          if mod_kwargs.key?(:tools) && mod_kwargs[:tools].is_a?(Array)
            mod_kwargs[:tools] = filter_out_write_tools(mod_kwargs[:tools])
          elsif mod_kwargs.key?("tools") && mod_kwargs["tools"].is_a?(Array)
            mod_kwargs["tools"] = filter_out_write_tools(mod_kwargs["tools"])
          end
        end

        [mod_args, mod_kwargs]
      end

      def append_guardrail_directives(base_prompt, directive_block)
        base_str = base_prompt.to_s
        return directive_block if base_str.strip.empty?

        "#{base_str}\n\n#{directive_block}"
      end

      def filter_out_write_tools(tools_list)
        tools_list.reject do |tool_entry|
          if tool_entry.is_a?(Class) || tool_entry.respond_to?(:tool_name)
            self.class.classify_tool(tool_entry) == :write_local
          else
            self.class.write_local_tool_name?(extract_schema_tool_name(tool_entry))
          end
        end
      end

      def extract_schema_tool_name(tool_entry)
        if tool_entry.is_a?(Hash)
          fn = tool_entry[:function] || tool_entry["function"]
          if fn.is_a?(Hash)
            fn_name = fn[:name] || fn["name"]
            return fn_name.to_s unless fn_name.nil?
          end
          direct_name = tool_entry[:name] || tool_entry["name"] ||
                        tool_entry[:tool_name] || tool_entry["tool_name"]
          return direct_name.to_s unless direct_name.nil?
        elsif tool_entry.respond_to?(:name) && !tool_entry.is_a?(Class)
          return tool_entry.name.to_s
        end

        tool_entry.to_s
      end

      def extract_token_usage(response)
        return nil if response.nil?

        raw_usage = if response.respond_to?(:usage)
                      response.usage
                    elsif response.is_a?(Hash)
                      response[:usage] || response["usage"] || response
                    end
        return nil if raw_usage.nil?

        prompt = read_usage_int(raw_usage, :prompt_tokens, "prompt_tokens", :input_tokens, "input_tokens")
        completion = read_usage_int(raw_usage, :completion_tokens, "completion_tokens", :output_tokens, "output_tokens")
        total = read_usage_int(raw_usage, :total_tokens, "total_tokens")

        return nil if prompt.nil? && completion.nil? && total.nil?

        p_val = prompt || 0
        c_val = completion || 0
        t_val = total.nil? ? (p_val + c_val) : total

        { prompt_tokens: p_val, completion_tokens: c_val, total_tokens: t_val }
      end

      def read_usage_int(obj, *keys)
        keys.each do |key|
          val = if obj.is_a?(Hash)
                  obj[key] if obj.key?(key)
                elsif key.is_a?(Symbol) && obj.respond_to?(key)
                  obj.public_send(key)
                end
          return val.to_i unless val.nil?
        end
        nil
      end

      def extract_send_message_value(data)
        return nil unless data.is_a?(Hash)

        tool = (data[:tool] || data["tool"] || data[:name] || data["name"]).to_s.strip
        return nil unless tool == "send_message"

        raw_args = data[:arguments] || data["arguments"] || data[:args] || data["args"]
        parsed = case raw_args
                 when Hash
                   raw_args
                 when String
                   begin
                     defined?(LLMJSON) ? LLMJSON.parse(raw_args) : JSON.parse(raw_args)
                   rescue StandardError
                     nil
                   end
                 end
        return nil unless parsed.is_a?(Hash)

        parsed["value"] || parsed[:value]
      end

      def unwrap_stage_result(raw_res, context, last_submitted_value = nil)
        res_str = raw_res.to_s
        match = res_str.match(/\ASuccessfully saved output to context key '(.+)'\z/m)
        return raw_res unless match

        key_name = match[1].to_s
        saved_val = context.get(key_name.to_sym) if context.respond_to?(:get)
        saved_str = saved_val.nil? ? nil : saved_val.to_s
        if saved_str && !saved_str.strip.empty? && !saved_str.start_with?("Successfully saved output to context key '")
          return saved_str
        end

        return last_submitted_value.to_s if last_submitted_value && !last_submitted_value.to_s.strip.empty?

        raw_res
      end

      def record_stage_thought(stage_trace, data)
        text = if data.is_a?(Hash)
                 data[:text] || data["text"] || data[:content] || data["content"] || data.inspect
               else
                 data.to_s
               end
        cleaned = text.to_s.strip
        return if cleaned.empty?

        push_trace_entry(stage_trace, "[thought] #{truncate_trace(cleaned, 400)}")
      end

      def record_stage_tool_start(stage_trace, data)
        entry = if data.is_a?(Hash)
                  tool = data[:tool] || data["tool"] || data[:name] || data["name"] || "unknown"
                  args = data[:args] || data["args"] || data[:arguments] || data["arguments"]
                  args_str = args ? truncate_trace(args.inspect, 200) : ""
                  args_str.empty? ? "[tool_start] #{tool}" : "[tool_start] #{tool} #{args_str}"
                else
                  "[tool_start] #{truncate_trace(data.to_s.strip, 200)}"
                end
        push_trace_entry(stage_trace, entry)
      end

      def record_stage_tool_end(stage_trace, data)
        entry = if data.is_a?(Hash)
                  tool = data[:tool] || data["tool"] || data[:name] || data["name"] || "unknown"
                  res = data[:result] || data["result"] || data[:output] || data["output"]
                  res_str = res ? truncate_trace(res.to_s.strip, 300) : ""
                  res_str.empty? ? "[tool_end] #{tool}" : "[tool_end] #{tool} => #{res_str}"
                else
                  "[tool_end] #{truncate_trace(data.to_s.strip, 300)}"
                end
        push_trace_entry(stage_trace, entry)
      end

      def push_trace_entry(stage_trace, entry)
        stage_trace << entry
        stage_trace.shift while stage_trace.length > STAGE_TRACE_LIMIT
      end

      def truncate_trace(str, limit)
        return str if str.length <= limit

        "#{str[0, limit]}..."
      end

      def synthesize_auto_handoff(stage, budget, stage_trace)
        summary = stage_trace.empty? ? "(no intermediate trace events recorded)" : stage_trace.join("\n")
        "[Stage :#{stage} auto-handoff after #{budget} turn limit]\n#{summary}"
      end

      def max_turns_exceeded?(response)
        response.to_s.strip.start_with?(MAX_TURNS_EXCEEDED_PREFIX)
      end

      def error_response?(response)
        response.to_s.strip.start_with?("Error:")
      end

      def stage_system_prompt(stage, stage_budget = nil)
        has_custom = @system_prompt && !@system_prompt.to_s.strip.empty?
        base_prefix = has_custom ? "#{@system_prompt}\n\n" : ""

        stage_instructions = case stage.to_sym
                             when :locate
                               <<~PROMPT
                                 You are operating in Stage 1 (:locate — Bug Localization Funnel) of the SWE-bench workflow.
                                 Be fast and surgical (aim for 2-4 turns):
                                 - Scope `grep_search` to narrow subdirectories with `max_results <= 30`; avoid repo-wide scans of release notes, migrations, or large data fixtures.
                                 - Strictly use read-only inspection tools to locate the exact files, classes, functions, line ranges, and root cause hypothesis.
                                 - Do NOT run git history archaeology; focus strictly on current working-tree source and test files.
                                 - As soon as the target implementation file(s) and relevant test file(s) are read and the root cause is clear, STOP exploring unrelated files and IMMEDIATELY call `send_message(key: "localization_report", value: "...")`.
                                 - Do NOT attempt to modify files or guess fixes without reading the source code.
                               PROMPT
                             when :reproduce
                               <<~PROMPT
                                 You are operating in Stage 2 (:reproduce — Minimal Reproduction Verification) of the SWE-bench workflow.
                                 Be fast and surgical (aim for 1-3 turns):
                                 - Using the localization report from Stage 1, run ONE targeted test or minimal `python -c` command via `run_verification` to observe the failure (Red Light).
                                 - Command rules for run_verification: pass single-line commands only (NEVER embed literal newlines inside python -c; use semicolons or single-line pytest invocations), and NEVER invoke blocked git subcommands (git show, git stash, git grep).
                                 - As soon as the failure is observed, IMMEDIATELY call `send_message(key: "reproduction_report", value: "...")`.
                                 - Do NOT modify application business logic or test files in this stage.
                               PROMPT
                             when :patch_and_verify
                               <<~PROMPT
                                 You are operating in Stage 3 (:patch_and_verify — Surgical Patch & Regression Gate) of the SWE-bench workflow.
                                 Apply a minimal, surgical patch ONLY to the necessary production source file(s) addressing the root cause identified in Stage 1 (do NOT leave temporary scripts or conflicting edits in test files unless specifically required by the issue, so `git diff` stays clean).
                                 - Prefer `edit_file(path, old_string, new_string)` for surgical partial edits inside large files or multi-class methods; if using `replace_symbol`, ALWAYS pass a qualified `ClassName.method_name` path (never a bare ambiguous name like `__init__`, `__getstate__`, `__setstate__`, `_setup`), and NEVER pass a class name to `replace_symbol` when updating a single method (it would overwrite the whole class). Immediately inspect `git diff -- <file>` after editing to verify indentation and minimal diff.
                                 - Pass single-line commands only to `run_verification` (no literal multiline newlines; no `git show`, `git stash`, or `git grep`). Delete any temporary reproduction scripts before finishing.
                                 - CRITICAL ANTI-TIMEOUT RULE: Stage 2 ALREADY proved Red Light. NEVER temporarily revert your fix to re-test the unpatched baseline, and NEVER run slow full-repository test sweeps once the targeted test file/class passes! As soon as your minimal production patch passes the targeted reproduction + directly related test module and `git status` / `git diff` is clean, IMMEDIATELY call `send_message(key: "patch_report", value: "...")` and stop.
                               PROMPT
                             end

        budget_guidance = if stage_budget && stage_budget.to_i > 0
                            "\n\nStage turn budget: up to #{stage_budget.to_i} turns. Call 'send_message' to submit your stage report before exhausting this budget."
                          else
                            ""
                          end

        "#{base_prefix}#{stage_instructions.strip}#{budget_guidance}".strip
      end

      def build_locate_prompt(prompt)
        <<~PROMPT
          [Stage 1: Bug Localization Funnel (:locate)]
          Issue Description:
          #{prompt}

          Deliver a structured Localization Report identifying:
          1. Suspect file paths and line ranges
          2. Relevant classes/methods/AST symbols
          3. Root cause hypothesis

          Submit your final Localization Report via send_message(key: "localization_report", value: "<report>").
        PROMPT
      end

      def build_reproduce_prompt(prompt, localization_report)
        <<~PROMPT
          [Stage 2: Minimal Reproduction Verification (:reproduce)]
          Original Issue:
          #{prompt}

          Stage 1 Localization Report:
          #{localization_report}

          Execute tests or reproduction commands to observe the bug failure (Red Light) and summarize the reproduction command and failure output.
          Submit your Reproduction Report via send_message(key: "reproduction_report", value: "<report>").
        PROMPT
      end

      def build_patch_and_verify_prompt(prompt, localization_report, reproduction_report)
        <<~PROMPT
          [Stage 3: Surgical Patch & Regression Gate (:patch_and_verify)]
          Original Issue:
          #{prompt}

          Stage 1 Localization Report:
          #{localization_report}

          Stage 2 Reproduction Report (Red Light):
          #{reproduction_report}

          Apply the minimal surgical fix and run the targeted test module(s) to verify Green Light (do NOT revert your fix or run full-repo test sweeps).
          Submit your final Patch & Verification Report via send_message(key: "patch_report", value: "<report>").
        PROMPT
      end

      def build_sibling_regression_followup_prompt(prompt, localization_report, reproduction_report, prior_patch_report, edited_files)
        files_note = edited_files.empty? ? "(none recorded)" : edited_files.join(", ")
        <<~PROMPT
          [RUNTIME GUARDRAIL: SIBLING_REGRESSION_GATE]
          You applied edits to #{files_note} and submitted `patch_report`, but no repository test runner (`pytest`, `tests/runtests.py`, `manage.py test`, `bin/test`, `python -m unittest`, `tox`) was executed after your latest edit.

          Original Issue:
          #{prompt}

          Stage 1 Localization Report:
          #{localization_report}

          Stage 2 Reproduction Report:
          #{reproduction_report}

          Prior Patch Report:
          #{prior_patch_report}

          Mandatory Bounded Verification Follow-Up:
          1. Run the targeted and directly adjacent module repository test file(s) (e.g., `pytest <related_test_file>`) via `run_verification` to verify both your fix and sibling tests.
          2. Do NOT run full-repository test sweeps, and delete any temporary reproduction scripts so `git status` stays clean.
          3. Resubmit your complete updated Patch & Verification Report via `send_message(key: "patch_report", value: "<report>")`.
        PROMPT
      end
    end
  end
end
