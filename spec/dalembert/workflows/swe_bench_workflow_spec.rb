# frozen_string_literal: true

require "ostruct"
require "rspec"

=begin
================================================================================
Test Suite: 3-Stage SWE-bench State Machine Workflow Specifications
Task ID: dynamic_tool_masking_and_swe_bench_workflow_003

1. Problem / Feature Tested:
   - Validates `Dalembert::Workflows::SweBenchWorkflow.classify_tool` across all
     four capability buckets (`:cloud_osint`, `:write_local`, `:exec_sandbox`, `:read_local`).
   - Validates `phase_tools_for(:locate | :reproduce | :patch_and_verify)` enforcing
     strict stage-level tool boundaries and SWE-bench temporal leakage prevention.
   - Validates `execute(context, prompt)` sequential 3-stage execution, event
     forwarding (`:thought`, `:tool_call_start`, `:tool_call_end`, `:phase_change`),
     context persistence (`:localization_report`, `:reproduction_report`, `:patch_report`),
     and early halting on `"Error: ..."` responses.

2. Method / Logic Used:
   - Defines lightweight `Descartes::Tool::Base` subclasses representing read,
     exec, and write local edge tools.
   - Stubs `Dalembert::Agent` stage execution to verify stage ordering, prompt
     propagation, event emission (`emit(event, data)`), and error short-circuiting.

3. Caveats & Future Development Considerations:
   - `Descartes::EventEmitter#emit(event, data = nil)` takes 1 or 2 arguments (`event`
     and a single `data` payload hash).
================================================================================
=end

=begin
================================================================================
Test Suite: Segmented Turn Quota, Unused-Turn Rollover & Auto-Handoff Specs
Task ID: hub_session_swe_bench_routing_and_budget_005

1. Problem / Feature Tested:
   - Validates `append_file` and `manage_imports` classification as `:write_local`
     (masked in Stage 1 & 2, unlocked in Stage 3).
   - Validates `DEFAULT_MAX_TURNS` and segmented turn budgeting (`6` -> `5` -> rollover
     remainder) across `build_stage_agent` and `execute`.
   - Validates turn tracking via `agent.llm.call_with_system` and fallback via
     `tool_turns` / `MAX_TURNS_EXCEEDED_PREFIX`.
   - Validates graceful auto-handoff on `MAX_TURNS_EXCEEDED_PREFIX` vs immediate
     short-circuiting on all other `"Error: ..."` responses.
================================================================================
=end

=begin
================================================================================
Test Suite: Retry Turn-Count Isolation & Stage 1-3 Hardened Prompts
Task ID: harden_swe_bench_retry_prompts_and_sandbox_isolation_011

1. Problem / Feature Tested:
   - Verifies that transient HTTP `429` retries inside `Dalembert::Agent`'s
     LLM retry wrapper run underneath `SweBenchWorkflow`'s outer turn tracker so
     1 logical turn with 2 transient retries still counts as 1 logical turn.
   - Verifies Stage 1, Stage 2, and Stage 3 system prompts contain anti-archaeology,
     single-line `run_verification`, `replace_symbol` AST safety, and anti-revert /
     anti-full-sweep early-exit rules.
================================================================================
=end

=begin
================================================================================
Test Suite: Raised Default Turn Budget (120) & Stage 3 Rollover Specs
Task ID: upgrade_swebench_turn_budget_and_astropy_eval_015

1. Problem / Feature Tested:
   - Validates `DEFAULT_MAX_TURNS == 120` with Stage 1 (`LOCATE_MAX_CAP = 6`) and
     Stage 2 (`REPRODUCE_MAX_CAP = 5`) unchanged so all extra budget rolls cleanly
     into Stage 3 (`115`, `118`, `113`, `114` across rollover/auto-handoff cases).
   - Validates explicit `max_turns: 45` override remains respected.
================================================================================
=end

=begin
================================================================================
Test Suite: Token Telemetry & Layer 3 Dynamic Runtime Guardrails Specs
Task ID: implement_token_telemetry_and_runtime_guardrails_021

1. Problem / Feature Tested:
   - Validates `guardrails:` toggle resolution via kwarg and `ENV["DALEMBERT_GUARDRAILS"]`.
   - Validates structured `:token_usage` events and `[TOKEN_USAGE]` thought lines
     for stages and workflow totals across OpenStruct/Struct/Hash/String LLM stubs.
   - Validates all 4 Layer 3 runtime guardrails (`EDIT_THRASH_STEPBACK`,
     `SIBLING_REGRESSION_GATE`, `ZERO_EDIT_WATCHDOG`,
     `POLICY_AND_ANTI_ARCHAEOLOGY`, and `CONVERGE_AND_SUBMIT`) and confirms
     all 4 guardrails stay inactive when `guardrails: false` while telemetry
     remains active.
================================================================================
=end

module RubyLLM
  class LLMService
    attr_reader :model unless method_defined?(:model)

    def initialize(**args)
      @model = args[:model]
    end unless method_defined?(:initialize)
  end
end

require "dalembert/profile_resolver"
require "dalembert/agent"
require "dalembert/workflows/swe_bench_workflow"

RSpec.describe Dalembert::Workflows::SweBenchWorkflow do
  def build_tool_class(tool_name_str)
    Class.new(Descartes::Tool::Base) do
      name tool_name_str
      description "Mock tool #{tool_name_str}"
    end
  end

  let(:read_file_tool)      { build_tool_class("read_file") }
  let(:grep_tool)           { build_tool_class("ripgrep") }
  let(:outline_tool)        { build_tool_class("get_outline") }
  let(:bash_tool)           { build_tool_class("bash") }
  let(:run_test_tool)       { build_tool_class("run_test") }
  let(:pytest_tool)         { build_tool_class("pytest") }
  let(:write_file_tool)     { build_tool_class("write_file") }
  let(:append_file_tool)    { build_tool_class("append_file") }
  let(:edit_file_tool)      { build_tool_class("edit_file") }
  let(:manage_imports_tool) { build_tool_class("manage_imports") }
  let(:apply_patch_tool)    { build_tool_class("apply_patch") }
  let(:ast_replace_tool)    { build_tool_class("ast_replace") }

  let(:all_local_tools) do
    [
      read_file_tool,
      grep_tool,
      outline_tool,
      bash_tool,
      run_test_tool,
      pytest_tool,
      write_file_tool,
      append_file_tool,
      edit_file_tool,
      manage_imports_tool,
      apply_patch_tool,
      ast_replace_tool
    ]
  end

  describe ".classify_tool" do
    it "classifies Dalembert::Tools::* classes as :cloud_osint" do
      expect(described_class.classify_tool(Dalembert::Tools::GithubRepoSurvey)).to eq(:cloud_osint)
      expect(described_class.classify_tool(Dalembert::Tools::GithubCodeSearch)).to eq(:cloud_osint)
      expect(described_class.classify_tool(Dalembert::Tools::DocFetcher)).to eq(:cloud_osint)
      expect(described_class.classify_tool(Dalembert::Tools::SpecInspector)).to eq(:cloud_osint)
      expect(described_class.classify_tool(Dalembert::Tools::KnowledgeStoreTool)).to eq(:cloud_osint)
    end

    it "classifies file mutation tools (including append_file and manage_imports) as :write_local" do
      expect(described_class.classify_tool(write_file_tool)).to eq(:write_local)
      expect(described_class.classify_tool(append_file_tool)).to eq(:write_local)
      expect(described_class.classify_tool(edit_file_tool)).to eq(:write_local)
      expect(described_class.classify_tool(manage_imports_tool)).to eq(:write_local)
      expect(described_class.classify_tool(apply_patch_tool)).to eq(:write_local)
      expect(described_class.classify_tool(ast_replace_tool)).to eq(:write_local)
      expect(described_class.classify_tool(build_tool_class("replace_file_content"))).to eq(:write_local)
      expect(described_class.classify_tool(build_tool_class("delete_file"))).to eq(:write_local)
      expect(described_class.classify_tool(build_tool_class("str_replace_editor"))).to eq(:write_local)
    end

    it "classifies command and test execution tools as :exec_sandbox" do
      expect(described_class.classify_tool(bash_tool)).to eq(:exec_sandbox)
      expect(described_class.classify_tool(run_test_tool)).to eq(:exec_sandbox)
      expect(described_class.classify_tool(pytest_tool)).to eq(:exec_sandbox)
      expect(described_class.classify_tool(build_tool_class("execute_command"))).to eq(:exec_sandbox)
      expect(described_class.classify_tool(build_tool_class("rspec"))).to eq(:exec_sandbox)
      expect(described_class.classify_tool(build_tool_class("cargo_test"))).to eq(:exec_sandbox)
    end

    it "classifies inspection and search tools as :read_local" do
      expect(described_class.classify_tool(read_file_tool)).to eq(:read_local)
      expect(described_class.classify_tool(grep_tool)).to eq(:read_local)
      expect(described_class.classify_tool(outline_tool)).to eq(:read_local)
      expect(described_class.classify_tool(build_tool_class("list_dir"))).to eq(:read_local)
      expect(described_class.classify_tool(build_tool_class("find_by_name"))).to eq(:read_local)
      expect(described_class.classify_tool(build_tool_class("view_file"))).to eq(:read_local)
    end
  end

  describe "#initialize" do
    around do |example|
      prev = ENV["DALEMBERT_GUARDRAILS"]
      ENV.delete("DALEMBERT_GUARDRAILS")
      example.run
    ensure
      if prev.nil?
        ENV.delete("DALEMBERT_GUARDRAILS")
      else
        ENV["DALEMBERT_GUARDRAILS"] = prev
      end
    end

    it "defaults max_turns to DEFAULT_MAX_TURNS (120) and guardrails to true" do
      workflow = described_class.new(tools: all_local_tools)
      expect(described_class::DEFAULT_MAX_TURNS).to eq(120)
      expect(workflow.max_turns).to eq(120)
      expect(workflow.guardrails).to be true
    end

    it "respects an explicit max_turns override" do
      workflow = described_class.new(tools: all_local_tools, max_turns: 45)
      expect(workflow.max_turns).to eq(45)
    end

    it "resolves guardrails from ENV['DALEMBERT_GUARDRAILS'] and allows explicit kwarg override" do
      %w[false 0 off FALSE Off].each do |falsy_val|
        ENV["DALEMBERT_GUARDRAILS"] = falsy_val
        expect(described_class.new(tools: all_local_tools).guardrails).to be false
      end

      ENV["DALEMBERT_GUARDRAILS"] = "false"
      expect(described_class.new(tools: all_local_tools, guardrails: true).guardrails).to be true

      ENV["DALEMBERT_GUARDRAILS"] = "true"
      expect(described_class.new(tools: all_local_tools, guardrails: false).guardrails).to be false
      expect(described_class.new(tools: all_local_tools, guardrails: "off").guardrails).to be false
    end

    it "does not leak workflow guardrail options into extra_kwargs forwarded to Dalembert::Agent" do
      workflow = described_class.new(
        tools: all_local_tools,
        guardrails: false,
        edit_thrash_threshold: 3,
        zero_edit_threshold: 5,
        soft_deadline_secs: 100.0,
        sibling_gate_max_turns: 6,
        sibling_gate_min_remaining: 4,
        clock_fn: -> { 0.0 }
      )
      expect(workflow.extra_kwargs).to eq({})
    end
  end

  describe "#phase_tools_for" do
    let(:workflow) do
      described_class.new(
        profile_name: "deepseek/deepseek-reasoner",
        tools: all_local_tools
      )
    end

    it "restricts Stage 1 (:locate) strictly to :read_local tools and non-GitHub cloud tools" do
      locate_tools = workflow.phase_tools_for(:locate)

      expect(locate_tools).to include(read_file_tool, grep_tool, outline_tool)
      expect(locate_tools).to include(
        Dalembert::Tools::DocFetcher,
        Dalembert::Tools::SpecInspector,
        Dalembert::Tools::KnowledgeStoreTool
      )
      expect(locate_tools).not_to include(
        bash_tool,
        run_test_tool,
        pytest_tool,
        write_file_tool,
        append_file_tool,
        edit_file_tool,
        manage_imports_tool,
        apply_patch_tool,
        ast_replace_tool,
        Dalembert::Tools::GithubRepoSurvey,
        Dalembert::Tools::GithubCodeSearch
      )
    end

    it "restricts Stage 2 (:reproduce) to :read_local + :exec_sandbox + resolved cloud tools (no :write_local)" do
      reproduce_tools = workflow.phase_tools_for(:reproduce)

      expect(reproduce_tools).to include(
        read_file_tool,
        grep_tool,
        outline_tool,
        bash_tool,
        run_test_tool,
        pytest_tool,
        Dalembert::Tools::DocFetcher
      )
      expect(reproduce_tools).not_to include(
        write_file_tool,
        append_file_tool,
        edit_file_tool,
        manage_imports_tool,
        apply_patch_tool,
        ast_replace_tool,
        Dalembert::Tools::GithubRepoSurvey,
        Dalembert::Tools::GithubCodeSearch
      )
    end

    it "grants Stage 3 (:patch_and_verify) :read_local + :write_local + :exec_sandbox + resolved cloud tools" do
      patch_tools = workflow.phase_tools_for(:patch_and_verify)

      expect(patch_tools).to include(
        read_file_tool,
        grep_tool,
        outline_tool,
        bash_tool,
        run_test_tool,
        pytest_tool,
        write_file_tool,
        append_file_tool,
        edit_file_tool,
        manage_imports_tool,
        apply_patch_tool,
        ast_replace_tool,
        Dalembert::Tools::DocFetcher
      )
      expect(patch_tools).not_to include(
        Dalembert::Tools::GithubRepoSurvey,
        Dalembert::Tools::GithubCodeSearch
      )
    end

    it "respects cloud_tools: [] and disabled_tools across all stages" do
      strict_workflow = described_class.new(
        tools: all_local_tools,
        cloud_tools: [],
        disabled_tools: ["pytest", "ast_replace"]
      )

      expect(strict_workflow.phase_tools_for(:locate)).to contain_exactly(
        read_file_tool,
        grep_tool,
        outline_tool
      )
      expect(strict_workflow.phase_tools_for(:reproduce)).to contain_exactly(
        read_file_tool,
        grep_tool,
        outline_tool,
        bash_tool,
        run_test_tool
      )
      expect(strict_workflow.phase_tools_for(:patch_and_verify)).to contain_exactly(
        read_file_tool,
        grep_tool,
        outline_tool,
        bash_tool,
        run_test_tool,
        write_file_tool,
        append_file_tool,
        edit_file_tool,
        manage_imports_tool,
        apply_patch_tool
      )
    end

    it "raises ArgumentError for an unknown stage" do
      expect { workflow.phase_tools_for(:unknown_stage) }.to raise_error(ArgumentError, /Unknown SWE-bench workflow stage/)
    end
  end

  describe "#execute" do
    let(:context) do
      store = {}
      ctx = double("Descartes::Context")
      allow(ctx).to receive(:set) { |k, v| store[k] = v }
      allow(ctx).to receive(:get) { |k| store[k] }
      allow(ctx).to receive(:store).and_return(store)
      ctx
    end

    let(:workflow) do
      described_class.new(
        profile_name: "deepseek/deepseek-reasoner",
        tools: all_local_tools,
        cloud_tools: []
      )
    end

    it "executes all 3 stages sequentially, forwards events, and stores stage reports in context" do
      thoughts = []
      phases = []
      tool_starts = []
      tool_ends = []

      workflow.on(:thought) { |msg| thoughts << msg }
      workflow.on(:phase_change) { |phase| phases << phase }
      workflow.on(:tool_call_start) { |payload| tool_starts << payload }
      workflow.on(:tool_call_end) { |payload| tool_ends << payload }

      stage_prompts = {}
      stage_tools_snapshot = {}

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        stage_name = kwargs[:name]
        stage_tools_snapshot[stage_name] = agent.enabled_tools

        allow(agent).to receive(:execute) do |_ctx, stage_prompt|
          stage_prompts[stage_name] = stage_prompt
          case stage_name
          when :swe_bench_locate
            agent.send(:emit, :thought, "Inspecting AST...") if agent.respond_to?(:emit, true)
            agent.send(:emit, :tool_call_start, { tool: "read_file", args: { "path" => "app.py" } }) if agent.respond_to?(:emit, true)
            agent.send(:emit, :tool_call_end, { tool: "read_file", result: "def bug(): pass" }) if agent.respond_to?(:emit, true)
            "Suspect file: app.py:10-20, off-by-one error"
          when :swe_bench_reproduce
            "Red Light confirmed: pytest test_app.py failed with AssertionError"
          when :swe_bench_patch_and_verify
            "Green Light confirmed: applied minimal patch to app.py and all 42 tests pass"
          end
        end

        agent
      }

      final_result = workflow.execute(context, "Fix off-by-one IndexError in app.py")

      expect(final_result).to eq("Green Light confirmed: applied minimal patch to app.py and all 42 tests pass")
      expect(phases).to eq(%i[locate reproduce patch_and_verify])
      expect(thoughts.join).to include("Phase 1/3 [:locate]")
      expect(thoughts.join).to include("Phase 2/3 [:reproduce]")
      expect(thoughts.join).to include("Phase 3/3 [:patch_and_verify]")
      expect(thoughts).to include("Inspecting AST...")
      expect(tool_starts).to eq([{ tool: "read_file", args: { "path" => "app.py" } }])
      expect(tool_ends).to eq([{ tool: "read_file", result: "def bug(): pass" }])

      expect(context.get(:localization_report)).to eq("Suspect file: app.py:10-20, off-by-one error")
      expect(context.get(:reproduction_report)).to eq("Red Light confirmed: pytest test_app.py failed with AssertionError")
      expect(context.get(:patch_report)).to eq("Green Light confirmed: applied minimal patch to app.py and all 42 tests pass")

      expect(stage_prompts[:swe_bench_reproduce]).to include("Suspect file: app.py:10-20, off-by-one error")
      expect(stage_prompts[:swe_bench_patch_and_verify]).to include("Suspect file: app.py:10-20, off-by-one error")
      expect(stage_prompts[:swe_bench_patch_and_verify]).to include("Red Light confirmed: pytest test_app.py failed with AssertionError")

      expect(stage_tools_snapshot[:swe_bench_locate]).not_to include(write_file_tool, append_file_tool, manage_imports_tool, bash_tool)
      expect(stage_tools_snapshot[:swe_bench_reproduce]).to include(bash_tool)
      expect(stage_tools_snapshot[:swe_bench_reproduce]).not_to include(write_file_tool, append_file_tool, manage_imports_tool)
      expect(stage_tools_snapshot[:swe_bench_patch_and_verify]).to include(write_file_tool, append_file_tool, manage_imports_tool, bash_tool)
    end

    it "allocates segmented turn quotas (6 -> 5 -> rollover) and rolls unused turns into Stage 3" do
      stage_budgets = {}
      stage_system_prompts = {}

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        stage_name = kwargs[:name]
        stage_budgets[stage_name] = kwargs[:max_turns]
        stage_system_prompts[stage_name] = kwargs[:system_prompt]

        allow(agent).to receive(:execute) do |_ctx, _stage_prompt|
          case stage_name
          when :swe_bench_locate
            3.times { |i| agent.send(:emit, :tool_call_start, { tool: "read_file", args: { "step" => i } }) }
            "Localized root cause in 3 turns"
          when :swe_bench_reproduce
            2.times { |i| agent.send(:emit, :tool_call_start, { tool: "bash", args: { "step" => i } }) }
            "Reproduced failure in 2 turns"
          when :swe_bench_patch_and_verify
            "Patched and verified"
          end
        end

        agent
      }

      result = workflow.execute(context, "Fix bug with rollover")

      expect(result).to eq("Patched and verified")
      expect(stage_budgets[:swe_bench_locate]).to eq(6)
      expect(stage_budgets[:swe_bench_reproduce]).to eq(5)
      expect(stage_budgets[:swe_bench_patch_and_verify]).to eq(115)

      expect(stage_system_prompts[:swe_bench_locate]).to include("Stage turn budget: up to 6 turns. Call 'send_message'")
      expect(stage_system_prompts[:swe_bench_reproduce]).to include("Stage turn budget: up to 5 turns. Call 'send_message'")
      expect(stage_system_prompts[:swe_bench_patch_and_verify]).to include("Stage turn budget: up to 115 turns. Call 'send_message'")

      # Assert Stage 1-3 hardened prompt rules
      expect(stage_system_prompts[:swe_bench_locate]).to include("Do NOT run git history archaeology")
      expect(stage_system_prompts[:swe_bench_reproduce]).to include("Command rules for run_verification: pass single-line commands only")
      expect(stage_system_prompts[:swe_bench_reproduce]).to include("git show, git stash, git grep")
      expect(stage_system_prompts[:swe_bench_patch_and_verify]).to include("Prefer `edit_file(path, old_string, new_string)`")
      expect(stage_system_prompts[:swe_bench_patch_and_verify]).to include("ClassName.method_name")
      expect(stage_system_prompts[:swe_bench_patch_and_verify]).to include("NEVER pass a class name to `replace_symbol`")
      expect(stage_system_prompts[:swe_bench_patch_and_verify]).to include("__getstate__")
      expect(stage_system_prompts[:swe_bench_patch_and_verify]).to include("Pass single-line commands only to `run_verification`")
      expect(stage_system_prompts[:swe_bench_patch_and_verify]).to include("CRITICAL ANTI-TIMEOUT RULE: Stage 2 ALREADY proved Red Light")
      expect(stage_system_prompts[:swe_bench_patch_and_verify]).to include("NEVER temporarily revert your fix")
    end

    it "tracks actual LLM invocations via call_with_system wrapping and forwards args cleanly" do
      stage_budgets = {}
      forwarded_calls = []

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        stage_name = kwargs[:name]
        stage_budgets[stage_name] = kwargs[:max_turns]

        llm = agent.llm
        allow(llm).to receive(:call_with_system) do |sys, msgs, **opts|
          forwarded_calls << [stage_name, sys, msgs, opts]
          "llm_ok"
        end

        allow(agent).to receive(:execute) do |_ctx, _stage_prompt|
          case stage_name
          when :swe_bench_locate
            3.times { llm.call_with_system("sys", ["msg"], tools: []) }
            5.times { |i| agent.send(:emit, :tool_call_start, { tool: "read_file", args: { "i" => i } }) }
            "Locate complete"
          when :swe_bench_reproduce
            2.times { llm.call_with_system("sys", ["msg"]) }
            4.times { |i| agent.send(:emit, :tool_call_start, { tool: "bash", args: { "i" => i } }) }
            "Reproduce complete"
          when :swe_bench_patch_and_verify
            "Patch complete"
          end
        end

        agent
      }

      result = workflow.execute(context, "Fix bug via llm_calls")
      expect(result).to eq("Patch complete")
      expect(stage_budgets).to eq(
        swe_bench_locate: 6,
        swe_bench_reproduce: 5,
        swe_bench_patch_and_verify: 115
      )
      expect(forwarded_calls.size).to eq(5)
      expect(forwarded_calls.first[3]).to eq(tools: [])
      expect(forwarded_calls.last[3]).to eq({})
    end

    it "counts a logical LLM turn only ONCE even when agent.llm retries transient 429 errors internally" do
      stage_budgets = {}
      recorded_sleeps = []
      http_attempts_by_stage = Hash.new(0)

      retryable_llm_cls = Class.new(RubyLLM::LLMService) do
        attr_reader :model
        attr_accessor :handler

        def initialize(**args)
          @model = args[:model]
        end

        def call_with_system(sys, msgs, **opts, &block)
          @handler.call(sys, msgs, **opts, &block)
        end
      end

      retry_workflow = described_class.new(
        profile_name: "deepseek/deepseek-reasoner",
        tools: all_local_tools,
        cloud_tools: [],
        llm_max_retries: 4,
        llm_retry_delays: [2.0, 5.0, 12.0, 25.0],
        llm_sleep_fn: ->(d) { recorded_sleeps << d }
      )

      allow(RubyLLM::LLMService).to receive(:new) do |**init_opts|
        retryable_llm_cls.allocate.tap { |o| o.send(:initialize, **init_opts) }
      end

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        stage_name = kwargs[:name]
        stage_budgets[stage_name] = kwargs[:max_turns]

        agent.llm.handler = lambda do |_sys, _msgs, **_opts|
          http_attempts_by_stage[stage_name] += 1
          if stage_name == :swe_bench_locate && http_attempts_by_stage[stage_name] <= 2
            raise RuntimeError, "HTTP 429 Too Many Requests"
          end

          "llm_ok"
        end

        allow(agent).to receive(:execute) do |_ctx, _stage_prompt|
          case stage_name
          when :swe_bench_locate
            agent.llm.call_with_system("sys", ["turn1"])
            "Locate complete after transient 429 retries"
          when :swe_bench_reproduce
            agent.llm.call_with_system("sys", ["turn1"])
            "Reproduce complete"
          when :swe_bench_patch_and_verify
            agent.llm.call_with_system("sys", ["turn1"])
            "Patch complete"
          end
        end

        agent
      }

      res = retry_workflow.execute(context, "Fix bug despite transient 429")
      expect(res).to eq("Patch complete")
      expect(http_attempts_by_stage[:swe_bench_locate]).to eq(3)
      expect(recorded_sleeps).to eq([2.0, 5.0])
      expect(stage_budgets).to eq(
        swe_bench_locate: 6,
        swe_bench_reproduce: 5,
        swe_bench_patch_and_verify: 118
      )
    end

    it "advances gracefully with auto-handoff when Stage 1 exceeds its sub-stage turn cap" do
      stage_budgets = {}
      stage_prompts = {}

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        stage_name = kwargs[:name]
        stage_budgets[stage_name] = kwargs[:max_turns]

        allow(agent).to receive(:execute) do |_ctx, stage_prompt|
          stage_prompts[stage_name] = stage_prompt
          case stage_name
          when :swe_bench_locate
            agent.send(:emit, :thought, "Found validator regex in django/contrib/auth/validators.py")
            agent.send(:emit, :tool_call_start, { tool: "read_file", args: { "path" => "validators.py" } })
            agent.send(:emit, :tool_call_end, { tool: "read_file", result: "regex = r'^[\\w.@+-]+$'" })
            "Error: Agent exceeded maximum allowed reasoning turns."
          when :swe_bench_reproduce
            "Red Light confirmed from auto-handoff"
          when :swe_bench_patch_and_verify
            "Green Light confirmed"
          end
        end

        agent
      }

      res = workflow.execute(context, "Fix regex bug")
      expect(res).to eq("Green Light confirmed")
      expect(stage_budgets).to eq(
        swe_bench_locate: 6,
        swe_bench_reproduce: 5,
        swe_bench_patch_and_verify: 113
      )
      handoff = context.get(:localization_report)
      expect(handoff).to start_with("[Stage :locate auto-handoff after 6 turn limit]\n")
      expect(handoff).to include("Found validator regex in django/contrib/auth/validators.py")
      expect(handoff).to include("validators.py")
      expect(stage_prompts[:swe_bench_reproduce]).to include("[Stage :locate auto-handoff after 6 turn limit]")
    end

    it "advances gracefully with auto-handoff when Stage 2 exceeds its sub-stage turn cap" do
      stage_budgets = {}

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        stage_name = kwargs[:name]
        stage_budgets[stage_name] = kwargs[:max_turns]

        allow(agent).to receive(:execute) do |_ctx, _stage_prompt|
          case stage_name
          when :swe_bench_locate
            "Localized to validators.py"
          when :swe_bench_reproduce
            agent.send(:emit, :tool_call_start, { tool: "run_test", args: { "cmd" => "pytest" } })
            agent.send(:emit, :tool_call_end, { tool: "run_test", result: "FAILED test_trailing_newline" })
            "Error: Agent exceeded maximum allowed reasoning turns."
          when :swe_bench_patch_and_verify
            "Green Light confirmed after Stage 2 auto-handoff"
          end
        end

        agent
      }

      res = workflow.execute(context, "Fix regex bug")
      expect(res).to eq("Green Light confirmed after Stage 2 auto-handoff")
      expect(stage_budgets).to eq(
        swe_bench_locate: 6,
        swe_bench_reproduce: 5,
        swe_bench_patch_and_verify: 114
      )
      handoff2 = context.get(:reproduction_report)
      expect(handoff2).to start_with("[Stage :reproduce auto-handoff after 5 turn limit]\n")
      expect(handoff2).to include("FAILED test_trailing_newline")
    end

    it "halts immediately if Stage 1 (:locate) returns an Error response" do
      stages_called = []

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        allow(agent).to receive(:execute) do
          stages_called << kwargs[:name]
          "Error: LLM timeout during localization"
        end
        agent
      }

      res = workflow.execute(context, "Fix bug")
      expect(res).to eq("Error: LLM timeout during localization")
      expect(stages_called).to eq([:swe_bench_locate])
      expect(context.get(:localization_report)).to eq("Error: LLM timeout during localization")
      expect(context.get(:reproduction_report)).to be_nil
      expect(context.get(:patch_report)).to be_nil
    end

    it "halts immediately if Stage 2 (:reproduce) returns an Error response" do
      stages_called = []

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        allow(agent).to receive(:execute) do
          stages_called << kwargs[:name]
          if kwargs[:name] == :swe_bench_locate
            "Localized to parser.rb:45"
          else
            "Error: Sandbox container disconnected"
          end
        end
        agent
      }

      res = workflow.execute(context, "Fix parser bug")
      expect(res).to eq("Error: Sandbox container disconnected")
      expect(stages_called).to eq(%i[swe_bench_locate swe_bench_reproduce])
      expect(context.get(:localization_report)).to eq("Localized to parser.rb:45")
      expect(context.get(:reproduction_report)).to eq("Error: Sandbox container disconnected")
      expect(context.get(:patch_report)).to be_nil
    end

    it "unwraps send_message confirmation strings to preserve real stage reports across stages" do
      stage_prompts = {}

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        stage_name = kwargs[:name]

        allow(agent).to receive(:execute) do |ctx, stage_prompt|
          stage_prompts[stage_name] = stage_prompt
          case stage_name
          when :swe_bench_locate
            ctx.set(:localization_report, "Real Stage 1 localization report")
            "Successfully saved output to context key 'localization_report'"
          when :swe_bench_reproduce
            ctx.set(:reproduction_report, "Real Stage 2 reproduction report")
            "Successfully saved output to context key 'reproduction_report'"
          when :swe_bench_patch_and_verify
            ctx.set(:patch_report, "Real Stage 3 patch report")
            "Successfully saved output to context key 'patch_report'"
          end
        end

        agent
      }

      res = workflow.execute(context, "Fix validator trailing newline")
      expect(res).to eq("Real Stage 3 patch report")
      expect(context.get(:localization_report)).to eq("Real Stage 1 localization report")
      expect(context.get(:reproduction_report)).to eq("Real Stage 2 reproduction report")
      expect(context.get(:patch_report)).to eq("Real Stage 3 patch report")
      expect(stage_prompts[:swe_bench_reproduce]).to include("Real Stage 1 localization report")
      expect(stage_prompts[:swe_bench_reproduce]).not_to include("Successfully saved output to context key")
      expect(stage_prompts[:swe_bench_patch_and_verify]).to include("Real Stage 2 reproduction report")
    end
  end

  describe "Token Usage Telemetry (Task 021)" do
    let(:context) do
      store = {}
      ctx = double("Descartes::Context")
      allow(ctx).to receive(:set) { |k, v| store[k] = v }
      allow(ctx).to receive(:get) { |k| store[k] }
      ctx
    end

    it "accumulates OpenStruct/Struct/Hash/String responses per stage and workflow, emitting :token_usage and [TOKEN_USAGE] thoughts even when guardrails: false" do
      now = 100.0
      wf = described_class.new(
        tools: all_local_tools,
        cloud_tools: [],
        guardrails: false,
        clock_fn: -> { now }
      )

      token_events = []
      thoughts = []
      wf.on(:token_usage) { |payload| token_events << payload }
      wf.on(:thought) { |msg| thoughts << msg }

      usage_struct_cls = Struct.new(:prompt_tokens, :completion_tokens, :total_tokens)

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        stage_name = kwargs[:name]
        llm = agent.llm

        allow(llm).to receive(:call_with_system) do |_sys, _msgs, **_opts|
          case stage_name
          when :swe_bench_locate
            OpenStruct.new(content: "loc", usage: { prompt_tokens: 100, completion_tokens: 20, total_tokens: 120 })
          when :swe_bench_reproduce
            OpenStruct.new(content: "rep", usage: usage_struct_cls.new(200, 40, 240))
          when :swe_bench_patch_and_verify
            nil # overridden per call below
          end
        end

        allow(agent).to receive(:execute) do |_ctx, _prompt|
          case stage_name
          when :swe_bench_locate
            now += 1.5
            2.times { llm.call_with_system("sys", ["m"]) }
            "Localized"
          when :swe_bench_reproduce
            now += 2.0
            llm.call_with_system("sys", ["m"])
            "Reproduced"
          when :swe_bench_patch_and_verify
            now += 4.5
            call_idx = 0
            allow(llm).to receive(:call_with_system) do
              call_idx += 1
              if call_idx == 1
                { usage: { "prompt_tokens" => 300, "completion_tokens" => 50 } }
              else
                "raw string without usage"
              end
            end
            2.times { llm.call_with_system("sys", ["m"]) }
            "Patched"
          end
        end

        agent
      }

      res = wf.execute(context, "Fix issue")
      expect(res).to eq("Patched")

      expect(token_events.size).to eq(4)
      expect(token_events[0]).to eq(
        scope: "stage",
        stage: "locate",
        llm_calls: 2,
        reported_calls: 2,
        prompt_tokens: 200,
        completion_tokens: 40,
        total_tokens: 240
      )
      expect(token_events[1]).to eq(
        scope: "stage",
        stage: "reproduce",
        llm_calls: 1,
        reported_calls: 1,
        prompt_tokens: 200,
        completion_tokens: 40,
        total_tokens: 240
      )
      expect(token_events[2]).to eq(
        scope: "stage",
        stage: "patch_and_verify",
        llm_calls: 2,
        reported_calls: 1,
        prompt_tokens: 300,
        completion_tokens: 50,
        total_tokens: 350
      )
      expect(token_events[3]).to eq(
        scope: "workflow",
        guardrails: false,
        llm_calls: 5,
        reported_calls: 4,
        prompt_tokens: 700,
        completion_tokens: 130,
        total_tokens: 830,
        elapsed_sec: 8.0
      )
      expect(wf.last_token_usage).to eq(token_events[3])

      parsed_lines = thoughts.join.lines.select { |l| l.include?("[TOKEN_USAGE] ") }.map do |line|
        JSON.parse(line.sub(/.*\[TOKEN_USAGE\]\s*/, ""))
      end
      expect(parsed_lines.size).to eq(4)
      expect(parsed_lines.last["scope"]).to eq("workflow")
      expect(parsed_lines.last["guardrails"]).to be false
      expect(parsed_lines.last["total_tokens"]).to eq(830)
      expect(parsed_lines.last["elapsed_sec"]).to eq(8.0)
    end

    it "emits stage and workflow token_usage even when Stage 1 halts early on Error" do
      wf = described_class.new(tools: all_local_tools, cloud_tools: [])
      token_events = []
      wf.on(:token_usage) { |payload| token_events << payload }

      allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
        agent = orig.call(**kwargs)
        llm = agent.llm
        allow(llm).to receive(:call_with_system).and_return(
          OpenStruct.new(usage: { prompt_tokens: 50, completion_tokens: 10, total_tokens: 60 })
        )
        allow(agent).to receive(:execute) do
          llm.call_with_system("sys", ["m"])
          "Error: upstream fatal error"
        end
        agent
      }

      expect(wf.execute(context, "Fix")).to eq("Error: upstream fatal error")
      expect(token_events.map { |e| e[:scope] }).to eq(%w[stage workflow])
      expect(token_events[0][:stage]).to eq("locate")
      expect(token_events[1][:total_tokens]).to eq(60)
    end
  end

  describe "Layer 3 Dynamic Runtime Guardrails (Task 021)" do
    let(:context) do
      store = {}
      ctx = double("Descartes::Context")
      allow(ctx).to receive(:set) { |k, v| store[k] = v }
      allow(ctx).to receive(:get) { |k| store[k] }
      ctx
    end

    describe "A. Anti-Oscillation / Edit-Thrash Step-Back (EDIT_THRASH_STEPBACK)" do
      let(:tool_schemas) do
        [
          { type: "function", function: { name: "read_file", parameters: {} } },
          { type: "function", function: { name: "edit_file", parameters: {} } },
          { type: "function", function: { name: "replace_symbol", parameters: {} } },
          { type: "function", function: { name: "run_verification", parameters: {} } },
          { type: "function", function: { name: "send_message", parameters: {} } }
        ]
      end

      it "ignores failed validation edits, then masks :write_local tools for 1 turn and injects EDIT_THRASH_STEPBACK after 4 valid edits on one file" do
        wf = described_class.new(tools: all_local_tools, cloud_tools: [], edit_thrash_threshold: 4)
        recorded_calls = []

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          stage_name = kwargs[:name]
          llm = agent.llm

          allow(llm).to receive(:call_with_system) do |*args, **opts|
            recorded_calls << { stage: stage_name, args: args, opts: opts }
            "ok"
          end

          allow(agent).to receive(:execute) do |_ctx, _prompt|
            case stage_name
            when :swe_bench_locate
              "Localized"
            when :swe_bench_reproduce
              "Reproduced"
            when :swe_bench_patch_and_verify
              # 2 failed validation edits should NOT count toward thrash threshold
              2.times do
                agent.send(:emit, :tool_call_start, { tool: "edit_file", arguments: { "path" => "./src/app.py" } })
                agent.send(:emit, :tool_call_end, { tool: "edit_file", result: "Error: Security validation failed: old_string not found" })
              end

              # 3 valid edits on src/app.py -> below threshold (4)
              3.times do
                agent.send(:emit, :tool_call_start, { tool: "edit_file", arguments: { "path" => "src/app.py" } })
                agent.send(:emit, :tool_call_end, { tool: "edit_file", result: "Updated src/app.py" })
              end
              llm.call_with_system(system_prompt: "base_sys", conversation_history: [], tools: tool_schemas)

              # 4th valid edit (via replace_symbol with ./src//app.py normalization) -> triggers step-back!
              agent.send(:emit, :tool_call_start, { tool: "replace_symbol", arguments: JSON.generate(file: "./src//app.py") })
              agent.send(:emit, :tool_call_end, { tool: "replace_symbol", result: "Replaced symbol" })

              # Cooldown turn (write tools masked + EDIT_THRASH_STEPBACK injected)
              llm.call_with_system(system_prompt: "base_sys", conversation_history: [], tools: tool_schemas)

              # Next turn after cooldown -> write tools restored, no repeated trigger
              llm.call_with_system(system_prompt: "base_sys", conversation_history: [], tools: tool_schemas)

              # Run pytest so Sibling Regression Gate doesn't re-enter
              agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "pytest tests/test_app.py" } })
              agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "10 passed" })
              "Patched after step-back"
            end
          end

          agent
        }

        expect(wf.execute(context, "Fix bug")).to eq("Patched after step-back")
        expect(recorded_calls.size).to eq(3)

        # Turn 1 (3 edits): write tools still present, no guardrail
        turn1_tool_names = recorded_calls[0][:opts][:tools].map { |t| t[:function][:name] }
        expect(turn1_tool_names).to include("edit_file", "replace_symbol", "read_file")
        expect(recorded_calls[0][:opts][:system_prompt]).not_to include("EDIT_THRASH_STEPBACK")

        # Turn 2 (after 4th edit): write tools masked out for 1 turn + directive injected
        turn2_tool_names = recorded_calls[1][:opts][:tools].map { |t| t[:function][:name] }
        expect(turn2_tool_names).to contain_exactly("read_file", "run_verification", "send_message")
        expect(recorded_calls[1][:opts][:system_prompt]).to include("[RUNTIME GUARDRAIL: EDIT_THRASH_STEPBACK]")
        expect(recorded_calls[1][:opts][:system_prompt]).to include("src/app.py")

        # Turn 3 (after cooldown): write tools restored, no repeat stepback
        turn3_tool_names = recorded_calls[2][:opts][:tools].map { |t| t[:function][:name] }
        expect(turn3_tool_names).to include("edit_file", "replace_symbol")
        expect(recorded_calls[2][:opts][:system_prompt]).not_to include("EDIT_THRASH_STEPBACK")
      end

      it "does not trigger EDIT_THRASH_STEPBACK when guardrails: false" do
        wf = described_class.new(tools: all_local_tools, cloud_tools: [], guardrails: false, edit_thrash_threshold: 2)
        recorded_calls = []

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          llm = agent.llm
          allow(llm).to receive(:call_with_system) do |*args, **opts|
            recorded_calls << opts
            "ok"
          end
          allow(agent).to receive(:execute) do
            if kwargs[:name] == :swe_bench_patch_and_verify
              3.times do
                agent.send(:emit, :tool_call_start, { tool: "edit_file", args: { "path" => "a.py" } })
                agent.send(:emit, :tool_call_end, { tool: "edit_file", result: "ok" })
              end
              llm.call_with_system("sys", [], tools: tool_schemas)
            end
            "Done"
          end
          agent
        }

        wf.execute(context, "Fix")
        expect(recorded_calls.last[:tools].map { |t| t[:function][:name] }).to include("edit_file")
      end
    end

    describe "B. Sibling Regression Gate (SIBLING_REGRESSION_GATE)" do
      it "runs ONE bounded follow-up pass when edits occurred without a post-edit repo test runner and remaining budget >= 8" do
        wf = described_class.new(tools: all_local_tools, cloud_tools: [], max_turns: 40)
        thoughts = []
        wf.on(:thought) { |m| thoughts << m }

        stage3_invocations = []
        followup_prompts = []

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          stage_name = kwargs[:name]
          llm = agent.llm
          allow(llm).to receive(:call_with_system).and_return(
            OpenStruct.new(usage: { prompt_tokens: 50, completion_tokens: 10, total_tokens: 60 })
          )

          allow(agent).to receive(:execute) do |ctx, prompt|
            case stage_name
            when :swe_bench_locate
              llm.call_with_system("s", ["m"])
              "Localized"
            when :swe_bench_reproduce
              llm.call_with_system("s", ["m"])
              "Reproduced"
            when :swe_bench_patch_and_verify
              stage3_invocations << kwargs[:max_turns]
              if stage3_invocations.size == 1
                # Ran pytest BEFORE latest edit, then only python -c AFTER latest edit -> gate MUST fire!
                agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "pytest tests/test_old.py" } })
                agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "1 passed" })
                agent.send(:emit, :tool_call_start, { tool: "edit_file", args: { "path" => "pkg/core.py" } })
                agent.send(:emit, :tool_call_end, { tool: "edit_file", result: "edited" })
                agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "python -c 'print(1)'" } })
                agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "1" })
                llm.call_with_system("s", ["m"])
                ctx.set(:patch_report, "Initial patch report (only python -c)")
                "Successfully saved output to context key 'patch_report'"
              else
                followup_prompts << prompt
                agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "pytest tests/test_core.py" } })
                agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "15 passed" })
                llm.call_with_system("s", ["m"])
                ctx.set(:patch_report, "Updated patch report with full sibling pytest verification")
                "Successfully saved output to context key 'patch_report'"
              end
            end
          end
          agent
        }

        res = wf.execute(context, "Fix pkg/core.py")
        expect(res).to eq("Updated patch report with full sibling pytest verification")
        expect(context.get(:patch_report)).to eq("Updated patch report with full sibling pytest verification")
        expect(stage3_invocations).to eq([38, 12])
        expect(followup_prompts.size).to eq(1)
        expect(followup_prompts.first).to include("[RUNTIME GUARDRAIL: SIBLING_REGRESSION_GATE]")
        expect(followup_prompts.first).to include("pkg/core.py")
        expect(thoughts.join).to include("[RUNTIME GUARDRAIL: SIBLING_REGRESSION_GATE]")
        expect(wf.last_token_usage[:llm_calls]).to eq(4)
        expect(wf.last_token_usage[:total_tokens]).to eq(240)
      end

      it "preserves prior valid patch_report if follow-up hits max_turns without resubmitting" do
        wf = described_class.new(tools: all_local_tools, cloud_tools: [], max_turns: 40)
        stage3_calls = 0

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          allow(agent).to receive(:execute) do |ctx, _prompt|
            if kwargs[:name] == :swe_bench_patch_and_verify
              stage3_calls += 1
              if stage3_calls == 1
                agent.send(:emit, :tool_call_start, { tool: "write_file", args: { "path" => "fix.py" } })
                agent.send(:emit, :tool_call_end, { tool: "write_file", result: "ok" })
                ctx.set(:patch_report, "Valid prior patch report")
                "Successfully saved output to context key 'patch_report'"
              else
                "Error: Agent exceeded maximum allowed reasoning turns."
              end
            else
              "Done"
            end
          end
          agent
        }

        res = wf.execute(context, "Fix issue")
        expect(stage3_calls).to eq(2)
        expect(res).to eq("Valid prior patch report")
        expect(context.get(:patch_report)).to eq("Valid prior patch report")
      end

      it "does NOT trigger when a repo test runner executed after the latest edit, or when remaining budget < 8, or when guardrails: false" do
        [
          { name: "post-edit pytest ran", max_turns: 40, guardrails: true, run_pytest: true },
          { name: "remaining budget < 8", max_turns: 9, guardrails: true, run_pytest: false },
          { name: "guardrails disabled", max_turns: 40, guardrails: false, run_pytest: false }
        ].each do |scenario|
          wf = described_class.new(tools: all_local_tools, cloud_tools: [], max_turns: scenario[:max_turns], guardrails: scenario[:guardrails])
          stage3_count = 0

          allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
            agent = orig.call(**kwargs)
            allow(agent).to receive(:execute) do
              if kwargs[:name] == :swe_bench_patch_and_verify
                stage3_count += 1
                agent.send(:emit, :tool_call_start, { tool: "edit_file", args: { "path" => "a.py" } })
                agent.send(:emit, :tool_call_end, { tool: "edit_file", result: "ok" })
                if scenario[:run_pytest]
                  agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "tests/runtests.py auth_tests" } })
                  agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "OK" })
                end
              end
              "Done"
            end
            agent
          }

          wf.execute(context, "Fix (#{scenario[:name]})")
          expect(stage3_count).to eq(1), "Expected 1 Stage 3 pass for #{scenario[:name]}, got #{stage3_count}"
        end
      end
    end

    describe "C. Zero-Edit Watchdog & Policy/Anti-Archaeology Circuit Breaker" do
      it "injects ZERO_EDIT_WATCHDOG after threshold zero-edit turns and stops once an edit succeeds" do
        wf = described_class.new(tools: all_local_tools, cloud_tools: [], zero_edit_threshold: 3)
        stage3_prompts = []

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          llm = agent.llm
          allow(llm).to receive(:call_with_system) do |sys, _msgs, **_opts|
            stage3_prompts << sys if kwargs[:name] == :swe_bench_patch_and_verify
            "ok"
          end

          allow(agent).to receive(:execute) do
            if kwargs[:name] == :swe_bench_patch_and_verify
              # Turns 1 & 2: below threshold (3)
              2.times { llm.call_with_system("base", ["m"]) }
              # Turn 3: reaches threshold -> ZERO_EDIT_WATCHDOG injected!
              llm.call_with_system("base", ["m"])
              # Now apply an edit
              agent.send(:emit, :tool_call_start, { tool: "edit_file", args: { "path" => "x.py" } })
              agent.send(:emit, :tool_call_end, { tool: "edit_file", result: "edited" })
              agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "pytest test_x.py" } })
              agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "passed" })
              # Turn 4: after edit -> watchdog cleared
              llm.call_with_system("base", ["m"])
            end
            "Done"
          end
          agent
        }

        wf.execute(context, "Fix")
        expect(stage3_prompts[0]).not_to include("ZERO_EDIT_WATCHDOG")
        expect(stage3_prompts[1]).not_to include("ZERO_EDIT_WATCHDOG")
        expect(stage3_prompts[2]).to include("[RUNTIME GUARDRAIL: ZERO_EDIT_WATCHDOG]")
        expect(stage3_prompts[3]).not_to include("ZERO_EDIT_WATCHDOG")
      end

      it "injects POLICY_AND_ANTI_ARCHAEOLOGY after >= 2 policy rejections or git archaeology attempts" do
        wf = described_class.new(tools: all_local_tools, cloud_tools: [])
        stage3_prompts = []

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          llm = agent.llm
          allow(llm).to receive(:call_with_system) do |sys, _msgs, **_opts|
            stage3_prompts << sys if kwargs[:name] == :swe_bench_patch_and_verify
            "ok"
          end

          allow(agent).to receive(:execute) do
            if kwargs[:name] == :swe_bench_patch_and_verify
              # Normal git diff / status must NOT trigger
              agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "git diff" } })
              agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "" })
              llm.call_with_system("base", ["m"])

              # 2 policy rejections
              agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "Error: Security policy rejected command containing '>'" })
              agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "Command 'mkdir foo' is not permitted by policy" })
              llm.call_with_system("base", ["m"])
            end
            "Done"
          end
          agent
        }

        wf.execute(context, "Fix")
        expect(stage3_prompts[0]).not_to include("POLICY_AND_ANTI_ARCHAEOLOGY")
        expect(stage3_prompts[1]).to include("[RUNTIME GUARDRAIL: POLICY_AND_ANTI_ARCHAEOLOGY]")
        expect(stage3_prompts[1]).to include("write_file")
        expect(stage3_prompts[1]).to include("pytest")

        # Verify git archaeology trigger path independently
        wf2 = described_class.new(tools: all_local_tools, cloud_tools: [])
        arch_prompts = []
        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          llm = agent.llm
          allow(llm).to receive(:call_with_system) do |sys, _msgs, **_opts|
            arch_prompts << sys if kwargs[:name] == :swe_bench_patch_and_verify
            "ok"
          end
          allow(agent).to receive(:execute) do
            if kwargs[:name] == :swe_bench_patch_and_verify
              agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "git log --all -n 5" } })
              agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "git branch -a" } })
              llm.call_with_system("base", ["m"])
            end
            "Done"
          end
          agent
        }
        wf2.execute(context, "Fix")
        expect(arch_prompts[0]).to include("[RUNTIME GUARDRAIL: POLICY_AND_ANTI_ARCHAEOLOGY]")
      end
    end

    describe "D. Soft-Deadline Convergence Nudge (CONVERGE_AND_SUBMIT)" do
      it "injects CONVERGE_AND_SUBMIT when Stage 3 has edits and elapsed >= soft_deadline_secs" do
        fake_now = 0.0
        wf = described_class.new(
          tools: all_local_tools,
          cloud_tools: [],
          soft_deadline_secs: 540.0,
          clock_fn: -> { fake_now }
        )
        stage3_prompts = []

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          llm = agent.llm
          allow(llm).to receive(:call_with_system) do |sys, _msgs, **_opts|
            stage3_prompts << sys if kwargs[:name] == :swe_bench_patch_and_verify
            "ok"
          end

          allow(agent).to receive(:execute) do
            if kwargs[:name] == :swe_bench_patch_and_verify
              # Elapsed >= 540s BEFORE any edits -> must NOT trigger yet
              fake_now = 545.0
              llm.call_with_system("base", ["m"])

              # Apply an edit -> now has_edits == true AND elapsed >= 540s -> triggers!
              agent.send(:emit, :tool_call_start, { tool: "edit_file", args: { "path" => "app.py" } })
              agent.send(:emit, :tool_call_end, { tool: "edit_file", result: "ok" })
              agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "pytest test_app.py" } })
              agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "ok" })
              llm.call_with_system("base", ["m"])
            end
            "Done"
          end
          agent
        }

        wf.execute(context, "Fix")
        expect(stage3_prompts[0]).not_to include("CONVERGE_AND_SUBMIT")
        expect(stage3_prompts[1]).to include("[RUNTIME GUARDRAIL: CONVERGE_AND_SUBMIT]")
        expect(stage3_prompts[1]).to include('send_message(key: "patch_report"')
      end

      it "injects CONVERGE_AND_SUBMIT when Stage 3 has edits, patch_budget >= 25, and remaining_turns <= 15" do
        wf = described_class.new(
          tools: all_local_tools,
          cloud_tools: [],
          max_turns: 30,
          zero_edit_threshold: 100
        )
        stage3_prompts = []

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          llm = agent.llm
          allow(llm).to receive(:call_with_system) do |sys, _msgs, **_opts|
            stage3_prompts << sys if kwargs[:name] == :swe_bench_patch_and_verify
            "ok"
          end

          allow(agent).to receive(:execute) do
            if kwargs[:name] == :swe_bench_patch_and_verify
              # patch_budget = 28 (30 - 1 locate - 1 reproduce)
              agent.send(:emit, :tool_call_start, { tool: "edit_file", args: { "path" => "app.py" } })
              agent.send(:emit, :tool_call_end, { tool: "edit_file", result: "ok" })
              agent.send(:emit, :tool_call_start, { tool: "run_verification", args: { "command" => "pytest test_app.py" } })
              agent.send(:emit, :tool_call_end, { tool: "run_verification", result: "ok" })

              # 13 turns -> remaining_turns goes 28 down to 16 (no trigger yet), then 14th turn -> remaining_turns == 15 -> triggers!
              14.times { llm.call_with_system("base", ["m"]) }
            end
            "Done"
          end
          agent
        }

        wf.execute(context, "Fix")
        expect(stage3_prompts[12]).not_to include("CONVERGE_AND_SUBMIT")
        expect(stage3_prompts[13]).to include("[RUNTIME GUARDRAIL: CONVERGE_AND_SUBMIT]")
      end

      it "skips SIBLING_REGRESSION_GATE when Stage 3 elapsed time has reached soft_deadline_secs" do
        fake_now = 100.0
        wf = described_class.new(
          tools: all_local_tools,
          cloud_tools: [],
          max_turns: 40,
          soft_deadline_secs: 540.0,
          clock_fn: -> { fake_now }
        )
        patch_calls = 0

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          allow(agent).to receive(:execute) do
            if kwargs[:name] == :swe_bench_patch_and_verify
              patch_calls += 1
              agent.send(:emit, :tool_call_start, { tool: "edit_file", args: { "path" => "app.py" } })
              agent.send(:emit, :tool_call_end, { tool: "edit_file", result: "ok" })
              fake_now += 560.0
            end
            "Done"
          end
          agent
        }

        wf.execute(context, "Fix")
        expect(patch_calls).to eq(1)
      end

      it "emits cumulative-in-stage heartbeat [TOKEN_USAGE] every 5 Stage 3 LLM calls" do
        wf = described_class.new(tools: all_local_tools, cloud_tools: [], max_turns: 30)
        thoughts = []
        wf.on(:thought) { |t| thoughts << t }

        usage_struct = Struct.new(:prompt_tokens, :completion_tokens, :total_tokens)
        resp_class = Struct.new(:content, :usage)

        allow(Dalembert::Agent).to receive(:new).and_wrap_original { |orig, **kwargs|
          agent = orig.call(**kwargs)
          llm = agent.llm
          allow(llm).to receive(:call_with_system) do |_sys, _msgs, **_opts|
            resp_class.new("ok", usage_struct.new(100, 20, 120))
          end
          allow(agent).to receive(:execute) do
            if kwargs[:name] == :swe_bench_patch_and_verify
              6.times { llm.call_with_system("base", ["m"]) }
            end
            "Done"
          end
          agent
        }

        wf.execute(context, "Fix")
        heartbeats = thoughts.select { |t| t.include?('"scope":"heartbeat"') && t.include?('"stage":"patch_and_verify"') }
        expect(heartbeats.size).to eq(1)
        expect(heartbeats.first).to include('"llm_calls":5')
        expect(heartbeats.first).to include('"total_tokens":600')
      end
    end
  end
end
