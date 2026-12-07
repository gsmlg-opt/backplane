ExUnit.start()

defmodule Backplane.CIWorkflowTest do
  use ExUnit.Case, async: true

  @dedicated_apps ~w(backplane_agent_runtime backplane_ai_protocol backplane_ai_protocol_testkit backplane_skill_protocol)

  @setup_beam_action "erlef/setup-beam@v1"
  @rust_action "dtolnay/rust-toolchain@stable"
  @elixir_pin "${{ env.ELIXIR_VERSION }}"
  @otp_pin "${{ env.OTP_VERSION }}"
  @rust_pin "${{ env.RUST_VERSION }}"

  @concurrency %{
    "group" => "${{ github.workflow }}-${{ github.ref }}",
    "cancel-in-progress" => true
  }

  @ci_metadata %{
    "name" => "CI",
    "on" => %{"push" => nil, "pull_request" => nil},
    "permissions" => %{"contents" => "read"},
    "concurrency" => @concurrency,
    "env" => %{
      "ELIXIR_VERSION" => "1.19.5",
      "OTP_VERSION" => "28.5.0.5",
      "RUST_VERSION" => "1.95.0",
      "MIX_ENV" => "dev"
    }
  }

  @test_metadata %{
    "name" => "Test",
    "on" => %{
      "push" => %{"branches" => ["main", "develop"]},
      "pull_request" => %{"branches" => ["main"]}
    },
    "permissions" => %{"contents" => "read"},
    "concurrency" => @concurrency,
    "env" => %{
      "ELIXIR_VERSION" => "1.18.4",
      "OTP_VERSION" => "28.5.0.5",
      "RUST_VERSION" => "1.95.0",
      "MIX_ENV" => "test",
      "PGHOST" => "/var/run/postgresql"
    }
  }

  @ci_cache_key "${{ runner.os }}-otp-${{ env.OTP_VERSION }}-elixir-${{ env.ELIXIR_VERSION }}-rust-${{ env.RUST_VERSION }}-mix-${{ env.MIX_ENV }}-job-${{ github.job }}-${{ hashFiles('**/mix.lock') }}"
  @ci_cache_prefix "${{ runner.os }}-otp-${{ env.OTP_VERSION }}-elixir-${{ env.ELIXIR_VERSION }}-rust-${{ env.RUST_VERSION }}-mix-${{ env.MIX_ENV }}-job-${{ github.job }}-"
  @test_cache_key "${{ runner.os }}-otp-${{ env.OTP_VERSION }}-elixir-${{ env.ELIXIR_VERSION }}-rust-${{ env.RUST_VERSION }}-mix-${{ env.MIX_ENV }}-job-${{ github.job }}-app-${{ matrix.app }}-${{ hashFiles('**/mix.lock') }}"
  @test_cache_prefix "${{ runner.os }}-otp-${{ env.OTP_VERSION }}-elixir-${{ env.ELIXIR_VERSION }}-rust-${{ env.RUST_VERSION }}-mix-${{ env.MIX_ENV }}-job-${{ github.job }}-app-${{ matrix.app }}-"
  @plt_cache_key "${{ runner.os }}-otp-${{ env.OTP_VERSION }}-elixir-${{ env.ELIXIR_VERSION }}-rust-${{ env.RUST_VERSION }}-mix-${{ env.MIX_ENV }}-job-${{ github.job }}-dialyzer-${{ hashFiles('**/mix.lock', 'apps/*/mix.exs', 'mix.exs') }}"
  @plt_cache_prefix "${{ runner.os }}-otp-${{ env.OTP_VERSION }}-elixir-${{ env.ELIXIR_VERSION }}-rust-${{ env.RUST_VERSION }}-mix-${{ env.MIX_ENV }}-job-${{ github.job }}-dialyzer-"

  @native_build_run "sudo apt-get update\nsudo apt-get install -y --no-install-recommends build-essential pkg-config libssl-dev\n"

  @runtime_runner_build_run ~S"""
  runner_directory="$RUNNER_TEMP/agent-runtime-code-mode-runner"
  mix backplane.code_mode.build --no-compile --output "$runner_directory"
  echo "BACKPLANE_CODE_MODE_RUNNER=$runner_directory/bin/backplane-code-mode-runner" >> "$GITHUB_ENV"
  """

  @test_native_build_run ~S"""
  if [ -f /etc/apt/apt-mirrors.txt ]; then
    printf 'https://archive.ubuntu.com/ubuntu\n' | sudo tee /etc/apt/apt-mirrors.txt
  fi
  sudo apt-get update
  sudo apt-get install -y --no-install-recommends build-essential pkg-config libssl-dev
  """

  @audio_tools_run "sudo apt-get install -y --no-install-recommends ffmpeg\n"
  @image_tools_run ~S"""
  sudo apt-get install -y --no-install-recommends python3-pil
  echo "BACKPLANE_IMAGE_PYTHON=/usr/bin/python3" >> "$GITHUB_ENV"
  """
  @audio_sdk_run ~S"""
  sudo apt-get install -y --no-install-recommends python3-venv
  python3 -m venv "$RUNNER_TEMP/audio-sdk-venv"
  "$RUNNER_TEMP/audio-sdk-venv/bin/python" -m pip install --disable-pip-version-check 'openai==2.26.0'
  "$RUNNER_TEMP/audio-sdk-venv/bin/python" -c 'from importlib.metadata import version; assert version("openai") == "2.26.0"'
  echo "BACKPLANE_AUDIO_SDK_PYTHON=$RUNNER_TEMP/audio-sdk-venv/bin/python" >> "$GITHUB_ENV"
  """

  @ai_setup_run ~S"""
  protocol_root="$GITHUB_WORKSPACE/tmp/ai-protocol"
  mkdir -p "$protocol_root/apps" "$protocol_root/config"
  cp -R apps/backplane_ai_protocol apps/backplane_ai_protocol_testkit "$protocol_root/apps/"
  cp mix.lock "$protocol_root/mix.lock"
  printf 'import Config\n' > "$protocol_root/config/config.exs"
  cat > "$protocol_root/mix.exs" <<'ELIXIR'
  defmodule Backplane.AiProtocol.CI.MixProject do
    use Mix.Project
    def project, do: [apps_path: "apps"]
  end
  ELIXIR
  """

  @runtime_command_setup_run ~S"""
  sudo apt-get install -y --no-install-recommends ca-certificates curl perl procps util-linux xz-utils
  coreutils_version="9.4"
  coreutils_sha256="ea613a4cf44612326e917201bbbcdfbd301de21ffc3b59b6e5c07e040b275e52"
  coreutils_archive="$RUNNER_TEMP/coreutils-${coreutils_version}.tar.xz"
  coreutils_source="$RUNNER_TEMP/coreutils-${coreutils_version}"
  curl --fail --location --silent --show-error \
    --output "$coreutils_archive" \
    "https://ftp.gnu.org/gnu/coreutils/coreutils-${coreutils_version}.tar.xz"
  echo "${coreutils_sha256}  ${coreutils_archive}" | sha256sum --check -
  tar -xJf "$coreutils_archive" -C "$RUNNER_TEMP"
  (
    cd "$coreutils_source"
    ./configure --disable-nls --without-selinux --enable-single-binary=symlinks
    make -j"$(nproc)"
  )
  coreutils_path="$coreutils_source/src/coreutils"
  test -x "$coreutils_path"
  test "$(uname -s)" = "Linux"
  test -r /proc/self/stat
  for command_name in setsid sh kill; do
    command_path="$(type -P "$command_name")"
    test -x "$command_path"
  done
  smoke_dir="$(mktemp -d)"
  trap 'rm -rf "$smoke_dir"' EXIT
  ln -s "$coreutils_path" "$smoke_dir/env"
  ln -s "$coreutils_path" "$smoke_dir/printf"
  ln -s "$coreutils_path" "$smoke_dir/sleep"
  test "$("$smoke_dir/env" "$smoke_dir/printf" '%s' runtime)" = "runtime"
  "$smoke_dir/sleep" 0
  echo "COREUTILS=$coreutils_path" >> "$GITHUB_ENV"
  echo "$coreutils_source/src" >> "$GITHUB_PATH"
  """

  @postgres_run ~S"""
  sudo install -d /usr/share/postgresql-common/pgdg
  sudo curl --fail --silent --show-error \
    --retry 4 --retry-all-errors --retry-max-time 240 \
    --connect-timeout 15 --max-time 60 \
    --output /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
    https://www.postgresql.org/media/keys/ACCC4CF8.asc
  . /etc/os-release
  echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt ${VERSION_CODENAME}-pgdg main" \
    | sudo tee /etc/apt/sources.list.d/pgdg.list
  sudo apt-get update
  sudo apt-get install -y postgresql-17 postgresql-server-dev-17 build-essential
  git clone --branch v0.8.0 --depth 1 https://github.com/pgvector/pgvector.git /tmp/pgvector
  make -C /tmp/pgvector with_llvm=no
  sudo make -C /tmp/pgvector with_llvm=no install
  sudo pg_ctlcluster 16 main stop || true
  sudo pg_dropcluster --stop 17 main || true
  sudo pg_createcluster 17 main --start --port 5432
  sudo -u postgres createuser --superuser "$USER" || true
  pg_isready -h "$PGHOST"
  """

  @test_run ~S"""
  mix "do" --app ${{ matrix.app }} test
  """

  setup_all do
    {:ok,
     ci_workflow: read_yaml_file!(".github/workflows/ci.yml"),
     test_workflow: read_yaml_file!(".github/workflows/test.yml"),
     ai_workflow: read_yaml_file!(".github/workflows/ai-protocol.yml"),
     runtime_workflow: read_yaml_file!(".github/workflows/agent-runtime.yml"),
     skill_workflow: read_yaml_file!(".github/workflows/skill-protocol.yml")}
  end

  test "CI has exact metadata, static jobs, and a dedicated workflow contract", %{
    ci_workflow: workflow
  } do
    assert Map.delete(workflow, "jobs") == @ci_metadata
    assert Map.has_key?(workflow, "on")
    refute Map.has_key?(workflow, true)

    assert workflow["jobs"] |> Map.keys() |> Enum.sort() ==
             ~w(compile credo dialyzer format workflow-contract)

    assert_standard_ci_job(
      workflow,
      "compile",
      "Compile",
      true,
      %{"name" => "Compile with warnings as errors", "run" => "mix compile --warnings-as-errors"}
    )

    assert_standard_ci_job(
      workflow,
      "format",
      "Format Check",
      false,
      %{"name" => "Check code formatting", "run" => "mix format --check-formatted"}
    )

    assert_standard_ci_job(
      workflow,
      "credo",
      "Credo",
      false,
      %{"name" => "Run Credo strict", "run" => "mix credo --strict"}
    )

    assert_dialyzer_job(workflow)
    assert_workflow_contract_job(workflow)
    assert_no_bypasses(workflow)
  end

  test "Test has the exact dynamic matrix, native services, cache, and command", %{
    test_workflow: workflow
  } do
    expected_apps = umbrella_apps() -- @dedicated_apps
    assert Map.delete(workflow, "jobs") == @test_metadata
    assert Map.has_key?(workflow, "on")
    refute Map.has_key?(workflow, true)
    assert Map.keys(workflow["jobs"]) == ["test"]

    job = job!(workflow, "test")
    matrix_apps = get_in(job, ["strategy", "matrix", "app"])

    assert matrix_apps != []
    assert matrix_apps == Enum.uniq(matrix_apps)
    assert matrix_apps == expected_apps

    assert Map.delete(job, "steps") == %{
             "name" => "Test (${{ matrix.app }})",
             "runs-on" => "ubuntu-24.04",
             "strategy" => %{
               "fail-fast" => false,
               "matrix" => %{"app" => expected_apps}
             }
           }

    assert_step_names(job, [
      "Checkout code",
      "Set up Elixir",
      "Set up Rust",
      "Set up qualified OpenClaw Node runtime",
      "Install native build dependencies",
      "Install audio media tools",
      "Install image codecs",
      "Install pinned OpenAI SDK for audio conformance",
      "Restore dependencies cache",
      "Clean cached umbrella applications",
      "Install dependencies",
      "Start PostgreSQL 17 with pgvector",
      "Prepare test database",
      "Compile umbrella applications",
      "Build verified MCP stdio guardian",
      "Install admin asset dependencies",
      "Run tests"
    ])

    assert_common_steps(job, true, @test_cache_key, @test_cache_prefix, @test_native_build_run)

    assert_step(job, %{
      "name" => "Set up qualified OpenClaw Node runtime",
      "if" => "matrix.app == 'backplane_host_agent'",
      "uses" => "actions/setup-node@v6",
      "with" => %{"node-version" => "24.22.1"}
    })

    assert_step(job, %{
      "name" => "Clean cached umbrella applications",
      "run" => "mix clean --only test"
    })

    assert_step(job, %{
      "name" => "Install audio media tools",
      "if" =>
        "contains(fromJSON('[\"backplane_api\",\"backplane_llama\",\"backplane_admin\"]'), matrix.app)",
      "run" => @audio_tools_run
    })

    assert_step(job, %{
      "name" => "Install image codecs",
      "if" =>
        ~s|contains(fromJSON('["backplane_api","backplane_llama","backplane_mcp","backplane"]'), matrix.app)|,
      "run" => @image_tools_run
    })

    assert_step(job, %{
      "name" => "Install pinned OpenAI SDK for audio conformance",
      "if" => "matrix.app == 'backplane_api'",
      "run" => @audio_sdk_run
    })

    assert_step(job, %{
      "name" => "Start PostgreSQL 17 with pgvector",
      "run" => @postgres_run
    })

    assert_step(job, %{"name" => "Prepare test database", "run" => "mix ecto.setup"})

    assert_step(job, %{
      "name" => "Compile umbrella applications",
      "run" => "mix compile"
    })

    assert_step(job, %{
      "name" => "Install admin asset dependencies",
      "if" => "matrix.app == 'backplane_admin'",
      "run" => "mix npm.install --frozen"
    })

    assert_step(job, %{
      "name" => "Run tests",
      "run" => @test_run
    })

    assert_no_bypasses(workflow)
  end

  test "AI Protocol owns protocol and Testkit checks behind package paths", %{
    ai_workflow: workflow
  } do
    assert_package_triggers(workflow, "AI Protocol", [
      "apps/backplane_ai_protocol/**",
      "apps/backplane_ai_protocol_testkit/**",
      ".github/workflows/ai-protocol.yml"
    ])

    assert Map.keys(workflow["jobs"]) == ["test"]
    job = job!(workflow, "test")

    assert Map.delete(job, "steps") == %{
             "name" => "Test (${{ matrix.app }})",
             "runs-on" => "ubuntu-24.04",
             "defaults" => %{"run" => %{"working-directory" => "tmp/ai-protocol"}},
             "strategy" => %{
               "fail-fast" => false,
               "matrix" => %{"app" => ~w(backplane_ai_protocol backplane_ai_protocol_testkit)}
             }
           }

    assert_package_steps(job, [
      "Prepare protocol-only umbrella",
      "Restore dependencies cache",
      "Install dependencies",
      "Compile with warnings as errors",
      "Run tests"
    ])

    assert_step(job, %{
      "name" => "Prepare protocol-only umbrella",
      "working-directory" => ".",
      "run" => @ai_setup_run
    })

    assert_package_cache(
      job,
      "ai-protocol",
      "tmp/ai-protocol/deps\ntmp/ai-protocol/_build\n",
      "app-${{ matrix.app }}-",
      [
        "mix.lock",
        "apps/backplane_ai_protocol*/mix.exs"
      ]
    )

    assert_step(job, %{"name" => "Install dependencies", "run" => "mix deps.get"})

    assert_step(job, %{
      "name" => "Compile with warnings as errors",
      "run" => "mix compile --warnings-as-errors"
    })

    assert_step(job, %{"name" => "Run tests", "run" => "mix test apps/${{ matrix.app }}/test"})
  end

  test "Agent Runtime owns standalone tests, prerequisites, and latest compatibility", %{
    runtime_workflow: workflow
  } do
    assert_package_triggers(workflow, "Agent Runtime", [
      "apps/backplane_agent_runtime/**",
      "apps/backplane_mcp_protocol/**",
      ".github/workflows/agent-runtime.yml",
      "scripts/verify_agent_runtime_package.sh",
      "test/agent_runtime_packages/pty_basic/**",
      "test/agent_runtime_packages/code_mode/**"
    ])

    assert workflow["jobs"] |> Map.keys() |> Enum.sort() ==
             ~w(agent-runtime-latest code-mode-package native-pty portable-command test)

    assert count_value(workflow, "denoland/setup-deno@v2") == 0

    job = job!(workflow, "test")

    assert Map.delete(job, "steps") == %{
             "name" => "Agent Runtime Tests",
             "runs-on" => "ubuntu-24.04",
             "defaults" => %{"run" => %{"working-directory" => "apps/backplane_agent_runtime"}}
           }

    assert_package_steps(job, [
      "Install native build dependencies",
      "Set up agent runtime command prerequisites",
      "Restore dependencies cache",
      "Install dependencies",
      "Compile with warnings as errors",
      "Build isolated Code Mode runner",
      "Build optional Linux PTY helper",
      "Build verified MCP stdio guardian",
      "Verify native PTY protocol",
      "Run tests",
      "Verify independent BEAM recovery",
      "Verify independent BEAM plugin completion"
    ])

    assert_step(job, %{"name" => "Install native build dependencies", "run" => @native_build_run})

    assert_step(job, %{
      "name" => "Build isolated Code Mode runner",
      "run" => @runtime_runner_build_run
    })

    assert_step(job, %{
      "name" => "Set up agent runtime command prerequisites",
      "run" => @runtime_command_setup_run
    })

    assert_package_cache(
      job,
      "agent-runtime",
      "apps/backplane_agent_runtime/deps\napps/backplane_agent_runtime/_build\n",
      "",
      ["apps/backplane_agent_runtime/mix.lock", "apps/backplane_agent_runtime/mix.exs"]
    )

    assert_step(job, %{"name" => "Install dependencies", "run" => "mix deps.get"})

    assert_step(job, %{
      "name" => "Compile with warnings as errors",
      "run" => "mix compile --warnings-as-errors"
    })

    assert_step(job, %{
      "name" => "Build optional Linux PTY helper",
      "run" => "mix backplane.pty.build"
    })

    assert_step(job, %{
      "name" => "Verify native PTY protocol",
      "run" => "python3 test/native/pty_protocol_test.py"
    })

    assert_step(job, %{"name" => "Run tests", "run" => "mix test"})

    assert_step(job, %{
      "name" => "Verify independent BEAM recovery",
      "run" =>
        ~s(python3 test/fixtures/run_reconciliation_cold.py "$RUNNER_TEMP/agent-runtime-cold-recovery")
    })

    assert_step(job, %{
      "name" => "Verify independent BEAM plugin completion",
      "run" =>
        ~s(python3 test/fixtures/run_plugin_completion_cold.py "$RUNNER_TEMP/agent-runtime-cold-plugin-completion")
    })

    native = job!(workflow, "native-pty")
    assert native["strategy"]["matrix"]["runner"] == ["ubuntu-24.04", "ubuntu-24.04-arm"]
    assert native["runs-on"] == "${{ matrix.runner }}"
    assert native["env"] == %{"PTY_PACKAGE_ONLY" => "1"}

    assert_step(native, %{
      "name" => "Verify native PTY source package and consumer",
      "run" => "bash scripts/verify_agent_runtime_package.sh"
    })

    portable = job!(workflow, "portable-command")

    assert portable["strategy"]["matrix"]["runner"] ==
             ["ubuntu-24.04", "macos-15-intel", "macos-latest"]

    assert portable["strategy"]["fail-fast"] == false
    assert portable["runs-on"] == "${{ matrix.runner }}"

    assert_step(portable, %{
      "name" => "Build portable command helper",
      "working-directory" => "${{ env.PACKAGE_DIRECTORY }}",
      "run" => "mix backplane.command.build"
    })

    assert_step(portable, %{
      "name" => "Verify command lifecycle and confirmed cleanup",
      "working-directory" => "${{ env.PACKAGE_DIRECTORY }}",
      "run" => "mix test test/backplane/agent_runtime/tools/local_command_portable_test.exs"
    })

    assert_step(portable, %{
      "name" => "Verify macOS pipe EOF and process retirement",
      "if" => "runner.os == 'macOS'",
      "working-directory" => "${{ env.PACKAGE_DIRECTORY }}",
      "run" => """
      python3 test/native/macos_pipe_protocol_test.py
      mix test test/backplane/agent_runtime/tools/local_command_eof_functional_test.exs
      """
    })

    assert_step(portable, %{
      "name" => "Build isolated Code Mode runner",
      "working-directory" => "${{ env.PACKAGE_DIRECTORY }}",
      "run" => @runtime_runner_build_run
    })

    assert [code_mode] =
             Enum.filter(portable["steps"], &(&1["name"] == "Verify Code Mode process lifecycle"))

    assert code_mode["working-directory"] == "${{ env.PACKAGE_DIRECTORY }}"
    assert code_mode["run"] =~ "lifecycle_capability(%{}) != :verified"
    assert code_mode["run"] =~ "codex_code_mode_os_cleanup_test.exs"

    package = job!(workflow, "code-mode-package")

    assert package["strategy"]["matrix"]["runner"] ==
             ["ubuntu-24.04", "ubuntu-24.04-arm", "macos-15-intel", "macos-latest"]

    assert package["strategy"]["fail-fast"] == false
    assert package["runs-on"] == "${{ matrix.runner }}"
    assert package["env"] == %{"CODE_MODE_PACKAGE_ONLY" => "1"}
    assert package["timeout-minutes"] == 30

    assert_package_steps(package, ["Verify candidate Hex consumer and relocated runner"])

    assert_step(package, %{
      "name" => "Verify candidate Hex consumer and relocated runner",
      "run" => "bash scripts/verify_agent_runtime_package.sh"
    })

    assert_agent_runtime_latest_job(workflow)
  end

  test "Skill Protocol retains package and HTTP integration coverage behind package paths", %{
    skill_workflow: workflow
  } do
    assert_package_triggers(workflow, "Skill Protocol", [
      "apps/backplane_skill_protocol/**",
      "scripts/verify_skill_protocol_package.sh",
      "scripts/skill_protocol_consumer_verify.exs",
      ".github/workflows/skill-protocol.yml"
    ])

    assert workflow["jobs"] |> Map.keys() |> Enum.sort() == ~w(integration package)

    assert_step(job!(workflow, "package"), %{
      "name" => "Verify standalone package and consumer",
      "run" => "unbuffer bash scripts/verify_skill_protocol_package.sh"
    })

    assert_step(job!(workflow, "integration"), %{
      "name" => "Run Skill Protocol HTTP integration",
      "run" =>
        "unbuffer mix test apps/backplane_api/test/backplane/api/skill_protocol_http_integration_test.exs apps/backplane_api/test/backplane/api/skill_protocol_router_test.exs apps/backplane_api/test/backplane/api/skill_protocol_telemetry_test.exs"
    })

    script = File.read!("scripts/verify_skill_protocol_package.sh")
    assert script =~ "mix compile --warnings-as-errors"
    assert script =~ "mix test"
    assert script =~ "skill_protocol_consumer_verify.exs"
  end

  test "main and dedicated test matrices partition all umbrella apps", %{
    test_workflow: main,
    ai_workflow: ai
  } do
    main_apps = get_in(main, ["jobs", "test", "strategy", "matrix", "app"])
    ai_apps = get_in(ai, ["jobs", "test", "strategy", "matrix", "app"])
    all_apps = main_apps ++ ai_apps ++ ~w(backplane_agent_runtime backplane_skill_protocol)
    assert Enum.sort(all_apps) == umbrella_apps()
    assert all_apps == Enum.uniq(all_apps)
  end

  test "CI setup-beam pins are step-local under a count-preserving mutation", %{
    ci_workflow: workflow
  } do
    job = job!(workflow, "compile")
    mutated_job = move_action_pin(job, @setup_beam_action, "elixir-version")

    assert count_value(job, @elixir_pin) == 1
    assert count_value(mutated_job, @elixir_pin) == 1

    assert_raise ExUnit.AssertionError, fn -> assert_setup_beam_step(mutated_job) end
  end

  test "Test Rust pin is step-local under a count-preserving mutation", %{
    test_workflow: workflow
  } do
    job = job!(workflow, "test")
    mutated_job = move_action_pin(job, @rust_action, "toolchain")

    assert count_value(job, @rust_pin) == 1
    assert count_value(mutated_job, @rust_pin) == 1

    assert_raise ExUnit.AssertionError, fn -> assert_rust_step(mutated_job) end
  end

  test "MCP extracted package and guardian execute on supported native platforms" do
    workflow = read_yaml_file!(".github/workflows/mcp-protocol.yml")
    job = job!(workflow, "package")

    assert job["strategy"]["matrix"]["runner"] ==
             ["ubuntu-24.04", "ubuntu-24.04-arm", "macos-15-intel", "macos-latest"]

    assert_step(job, %{
      "name" => "Verify extracted MCP package and native cleanup",
      "run" => "bash scripts/verify_mcp_protocol_package.sh"
    })

    script = File.read!("scripts/verify_mcp_protocol_package.sh")
    assert script =~ "CC=false mix compile --warnings-as-errors"
    assert script =~ "mix backplane.mcp.stdio.build"
    assert script =~ "test/native/stdio_guardian_protocol_test.py"
    assert script =~ "mix run verify.exs"
  end

  defp assert_standard_ci_job(workflow, id, name, native?, command_step) do
    job = job!(workflow, id)
    assert Map.delete(job, "steps") == %{"name" => name, "runs-on" => "ubuntu-24.04"}

    native_names =
      if native?,
        do: ["Set up Rust", "Install native build dependencies"],
        else: []

    assert_step_names(
      job,
      ["Checkout code", "Set up Elixir"] ++
        native_names ++
        ["Restore dependencies cache", "Install dependencies", command_step["name"]]
    )

    assert_common_steps(job, native?, @ci_cache_key, @ci_cache_prefix)
    assert_step(job, command_step)
  end

  defp assert_dialyzer_job(workflow) do
    job = job!(workflow, "dialyzer")
    assert Map.delete(job, "steps") == %{"name" => "Dialyzer", "runs-on" => "ubuntu-24.04"}

    assert_step_names(job, [
      "Checkout code",
      "Set up Elixir",
      "Set up Rust",
      "Install native build dependencies",
      "Restore dependencies cache",
      "Install dependencies",
      "Restore Dialyzer PLT cache",
      "Create PLT directory",
      "Build PLT if needed",
      "Run Dialyzer"
    ])

    assert_common_steps(job, true, @ci_cache_key, @ci_cache_prefix)

    assert_step(job, %{
      "name" => "Restore Dialyzer PLT cache",
      "uses" => "actions/cache@v6",
      "id" => "dialyzer-cache",
      "with" => %{
        "path" => "priv/plts",
        "key" => @plt_cache_key,
        "restore-keys" => @plt_cache_prefix
      }
    })

    assert_step(job, %{"name" => "Create PLT directory", "run" => "mkdir -p priv/plts"})

    assert_step(job, %{
      "name" => "Build PLT if needed",
      "if" => "steps.dialyzer-cache.outputs.cache-hit != 'true'",
      "run" => "mix dialyzer --plt"
    })

    assert_step(job, %{"name" => "Run Dialyzer", "run" => "mix dialyzer --format raw"})
  end

  defp assert_agent_runtime_latest_job(workflow) do
    job = job!(workflow, "agent-runtime-latest")

    assert Map.delete(job, "steps") == %{
             "name" => "Agent Runtime (Elixir 1.20 / OTP 29)",
             "runs-on" => "ubuntu-24.04",
             "env" => %{"MIX_ENV" => "prod"}
           }

    assert_step_names(job, [
      "Checkout code",
      "Set up latest Elixir",
      "Install package dependencies",
      "Compile package strictly"
    ])

    assert_step(job, %{
      "name" => "Install package dependencies",
      "working-directory" => "apps/backplane_agent_runtime",
      "run" => "mix deps.get"
    })

    assert_step(job, %{"name" => "Checkout code", "uses" => "actions/checkout@v7"})

    assert_step(job, %{
      "name" => "Set up latest Elixir",
      "uses" => @setup_beam_action,
      "with" => %{"elixir-version" => "1.20.1", "otp-version" => "29.0.2"}
    })

    assert_step(job, %{
      "name" => "Compile package strictly",
      "working-directory" => "apps/backplane_agent_runtime",
      "run" => "mix compile --force --warnings-as-errors"
    })
  end

  defp assert_workflow_contract_job(workflow) do
    job = job!(workflow, "workflow-contract")

    assert Map.delete(job, "steps") == %{
             "name" => "Workflow Contract",
             "runs-on" => "ubuntu-24.04"
           }

    assert_step_names(job, [
      "Checkout code",
      "Set up Elixir",
      "Set up Rust",
      "Install native build dependencies",
      "Restore dependencies cache",
      "Install dependencies",
      "Verify CI workflow contract",
      "Verify release workflow contract",
      "Verify Codex Anthropic projection",
      "Verify publication helpers"
    ])

    assert_common_steps(job, true, @ci_cache_key, @ci_cache_prefix)

    assert_step(job, %{
      "name" => "Verify CI workflow contract",
      "run" => "mix run --no-start test/ci_workflow_test.exs"
    })

    assert_step(job, %{
      "name" => "Verify Codex Anthropic projection",
      "run" => "mix run --no-start test/anthropic_codex_projection_test.exs"
    })

    release_contract =
      Enum.find(job["steps"], &(&1["name"] == "Verify release workflow contract"))

    assert release_contract["run"] =~ "test/release_config_test.exs"
    assert release_contract["run"] =~ "test/hex_release_dependencies_test.exs"
    assert release_contract["run"] =~ "test/release_workflow_split_test.exs"
    helpers = Enum.find(job["steps"], &(&1["name"] == "Verify publication helpers"))
    assert helpers["run"] =~ "test_*publication*.py"
    assert helpers["run"] =~ "test_stage_docker_image.py"
  end

  defp assert_common_steps(job, native?, cache_key, cache_prefix, native_run \\ @native_build_run) do
    assert_step(job, %{"name" => "Checkout code", "uses" => "actions/checkout@v7"})
    assert_setup_beam_step(job)

    if native? do
      assert_rust_step(job)

      assert_step(job, %{
        "name" => "Install native build dependencies",
        "run" => native_run
      })
    end

    assert_step(job, %{
      "name" => "Restore dependencies cache",
      "uses" => "actions/cache@v6",
      "with" => %{
        "path" => "deps\n_build\n",
        "key" => cache_key,
        "restore-keys" => cache_prefix
      }
    })

    assert_step(job, %{"name" => "Install dependencies", "run" => "mix deps.get"})
  end

  defp assert_setup_beam_step(job) do
    assert_step(job, %{
      "name" => "Set up Elixir",
      "uses" => @setup_beam_action,
      "with" => %{"elixir-version" => @elixir_pin, "otp-version" => @otp_pin}
    })
  end

  defp assert_rust_step(job) do
    assert_step(job, %{
      "name" => "Set up Rust",
      "uses" => @rust_action,
      "with" => %{"toolchain" => @rust_pin}
    })
  end

  defp assert_package_triggers(workflow, name, paths) do
    assert workflow["name"] == name

    assert workflow["on"] == %{
             "push" => %{"paths" => paths},
             "pull_request" => %{"paths" => paths}
           }

    assert workflow["permissions"] == %{"contents" => "read"}
    assert workflow["concurrency"] == @concurrency
    assert workflow["env"]["ELIXIR_VERSION"] == "1.18.4"
    assert workflow["env"]["OTP_VERSION"] == "28.5.0.5"
    assert_no_bypasses(workflow)
  end

  defp assert_package_steps(job, steps) do
    assert_step_names(job, ["Checkout code", "Set up Elixir" | steps])
    assert_step(job, %{"name" => "Checkout code", "uses" => "actions/checkout@v7"})
    assert_setup_beam_step(job)
  end

  defp assert_package_cache(job, package, path, suffix, lockfiles) do
    prefix =
      "${{ runner.os }}-otp-${{ env.OTP_VERSION }}-elixir-${{ env.ELIXIR_VERSION }}-#{package}-mix-${{ env.MIX_ENV }}-#{suffix}"

    hashes = Enum.map_join(lockfiles, ", ", &"'#{&1}'")

    assert_step(job, %{
      "name" => "Restore dependencies cache",
      "uses" => "actions/cache@v6",
      "with" => %{
        "path" => path,
        "key" => prefix <> "${{ hashFiles(#{hashes}) }}",
        "restore-keys" => prefix
      }
    })
  end

  defp umbrella_apps do
    mix_files = Path.wildcard("apps/*/mix.exs") |> Enum.sort()
    assert mix_files != []

    apps =
      Enum.map(mix_files, fn path ->
        matches =
          Regex.scan(~r/\bapp:\s*:([a-z][a-z0-9_]*)\b/, File.read!(path), capture: :all_but_first)

        case matches do
          [[app]] -> app
          _ -> flunk("#{path} must declare exactly one app, found #{inspect(matches)}")
        end
      end)

    assert length(apps) == length(mix_files)
    assert length(Enum.uniq(apps)) == length(mix_files)
    Enum.sort(apps)
  end

  defp job!(workflow, id) do
    assert %{"jobs" => jobs} = workflow
    assert %{^id => job} = jobs
    job
  end

  defp assert_step_names(job, expected) do
    actual = Enum.map(job["steps"], & &1["name"])

    assert length(actual) == length(expected)
    assert Enum.sort(actual) == Enum.sort(expected)
  end

  defp assert_step(job, expected) do
    matches = Enum.filter(job["steps"], &(&1["name"] == expected["name"]))
    assert [step] = matches
    assert step == expected
  end

  defp assert_no_bypasses(workflow) do
    for {_id, job} <- workflow["jobs"] do
      assert_not_bypassed(job)
      Enum.each(job["steps"], &assert_not_bypassed/1)
    end
  end

  defp assert_not_bypassed(item) do
    refute item["if"] in [false, "false", "${{ false }}", "${{false}}"]
    refute item["continue-on-error"] in [true, "true", "${{ true }}", "${{true}}"]
  end

  defp move_action_pin(job, action, pin_key) do
    source_step = action_step!(job, action)
    pin_value = get_in(source_step, ["with", pin_key])
    assert is_binary(pin_value)

    steps =
      Enum.map(job["steps"], fn step ->
        cond do
          step["uses"] == action ->
            Map.put(step, "with", Map.delete(step["with"], pin_key))

          step["name"] == "Checkout code" ->
            Map.put(step, pin_key, pin_value)

          true ->
            step
        end
      end)

    Map.put(job, "steps", steps)
  end

  defp action_step!(job, action) do
    matches = Enum.filter(job["steps"], &(&1["uses"] == action))
    assert [step] = matches
    step
  end

  defp count_value(term, target) when is_map(term) do
    term |> Map.values() |> Enum.map(&count_value(&1, target)) |> Enum.sum()
  end

  defp count_value(term, target) when is_list(term) do
    term |> Enum.map(&count_value(&1, target)) |> Enum.sum()
  end

  defp count_value(value, value), do: 1
  defp count_value(_term, _target), do: 0
  defp read_yaml_file!(path), do: path |> File.read!() |> read_yaml!()

  defp read_yaml!(bytes) do
    {:ok, document} = Formata.decode(bytes, :yaml)
    document
  end
end
