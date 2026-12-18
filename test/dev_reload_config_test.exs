ExUnit.start()

defmodule Backplane.DevReloadConfigTest do
  use ExUnit.Case, async: true

  test "cached vendor chunks remain readable while the reloader enters an umbrella app" do
    # Mix changes the VM working directory before pushing the child project.
    # Reproduce that interval outside the test VM.
    script = """
    Mix.start()
    Code.compile_file("mix.exs")
    build = Mix.Project.build_path()
    Code.prepend_path(Path.join(build, "lib/duskmoon_bundler/ebin"))
    chunk = "chunks/reload-test-" <> System.pid()
    file = Path.join([build, "duskmoon_bundler/vendor", chunk <> ".js"])
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "export default 1", [:exclusive])

    try do
      File.cd!("apps/backplane_admin", fn ->
        {:ok, "export default 1"} = DuskmoonBundler.JS.Vendor.read(chunk)
      end)
    after
      File.rm!(file)
    end
    """

    {output, status} =
      System.cmd("elixir", ["--erl", "+S 2:2", "-e", script],
        cd: Path.expand("..", __DIR__),
        env: [{"MIX_ENV", "dev"}, {"MIX_BUILD_ROOT", nil}, {"MIX_BUILD_PATH", nil}],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end

  test "reloads the AI protocol app from both development endpoints" do
    config =
      Path.expand("../config/dev.exs", __DIR__)
      |> Config.Reader.read!(env: :dev)

    api_reloadable_apps =
      config
      |> Keyword.fetch!(:backplane_api)
      |> Keyword.fetch!(Backplane.Api.Endpoint)
      |> Keyword.fetch!(:reloadable_apps)

    admin_reloadable_apps =
      config
      |> Keyword.fetch!(:backplane_admin)
      |> Keyword.fetch!(Backplane.Admin.Endpoint)
      |> Keyword.fetch!(:reloadable_apps)

    assert :backplane_ai_protocol in api_reloadable_apps
    assert :backplane_ai_protocol in admin_reloadable_apps
    assert api_reloadable_apps == admin_reloadable_apps
  end
end
