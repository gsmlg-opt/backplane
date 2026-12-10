defmodule Backplane.Api.MarketplaceTest do
  use Backplane.Api.ConnCase, async: false
  alias Backplane.{Clients, Plugins, Repo}
  alias Backplane.Plugins.Marketplaces
  alias Backplane.PluginProtocol.{Archive, Manifest}
  alias Backplane.Settings.Setting

  defp candidate(name, contents, attrs \\ %{}) do
    files = %{
      "plugin.json" => Formata.JSON.encode!(%{"$schema" => Manifest.schema(), "name" => name}),
      "assets/example" => contents
    }

    {:ok, release} = Plugins.import_files(files, attrs)
    release
  end

  defp publish(release) do
    {:ok, release} = Plugins.publish_release(release.id)
    release
  end

  test "the built-in marketplace serves the shared Git repository and registries before configuration",
       %{
         conn: conn
       } do
    market = Marketplaces.backplane!()
    assert market.release_ids == []
    assert {:error, :built_in} = Marketplaces.delete(market)

    assert conn
           |> get("/marketplaces/backplane/plugin-protocol/v1/catalog")
           |> json_response(200) ==
             %{"data" => [], "next_cursor" => nil}

    for agent <- ~w(sigma synapsis) do
      assert conn
             |> get("/marketplaces/backplane/#{agent}/plugin-protocol/v1/catalog")
             |> json_response(200) ==
               %{"data" => [], "next_cursor" => nil}
    end

    assert conn
           |> get("/marketplaces/backplane/other/plugin-protocol/v1/catalog")
           |> response(404)

    assert <<"001e# service=git-upload-pack\n0000", _::binary>> =
             conn
             |> get("/marketplaces/backplane/info/refs?service=git-upload-pack")
             |> response(200)

    assert conn
           |> get("/marketplaces/backplane.git/info/refs?service=git-upload-pack")
           |> redirected_to(308) ==
             "/marketplaces/backplane/info/refs?service=git-upload-pack"

    for path <- ["missing.git", "backplane.git.git"] do
      assert conn
             |> get("/marketplaces/#{path}/info/refs?service=git-upload-pack")
             |> response(404)
    end
  end

  describe "built-in marketplace artifact downloads" do
    setup %{conn: conn} do
      release = candidate("tools", "resumable archive")
      {:ok, market} = Marketplaces.update(Marketplaces.backplane!(), %{release_ids: [release.id]})
      {:ok, _, token} = Clients.issue_client(%{name: "reader", scopes: ["plugin::read"]})

      %{
        reader: put_req_header(conn, "authorization", "Bearer " <> token),
        url: "/marketplaces/backplane/plugin-protocol/v1/artifacts/" <> release.artifact_digest,
        etag: ~s("#{release.artifact_digest}"),
        bytes: release.artifact,
        market: market
      }
    end

    test "full downloads advertise ranges and a matching If-None-Match takes precedence", %{
      reader: reader,
      url: url,
      bytes: bytes,
      etag: etag
    } do
      full = get(reader, url)
      assert response(full, 200) == bytes
      assert get_resp_header(full, "accept-ranges") == ["bytes"]
      assert get_resp_header(full, "content-length") == [to_string(byte_size(bytes))]
      assert get_resp_header(full, "etag") == [etag]

      cached =
        reader
        |> put_req_header("if-none-match", etag)
        |> put_req_header("range", "bytes=0-0")
        |> get(url)

      assert response(cached, 304) == ""
      assert get_resp_header(cached, "etag") == [etag]
    end

    test "single byte ranges return exact intervals with the original digest", %{
      reader: reader,
      url: url,
      bytes: bytes,
      etag: etag
    } do
      size = byte_size(bytes)
      last = size - 1

      for {range, first, last_byte} <- [
            {"bytes=0-0", 0, 0},
            {"bytes=1-3", 1, 3},
            {"bytes=4-", 4, last},
            {"bytes=-3", size - 3, last},
            {"bytes=#{last}-#{size}", last, last}
          ] do
        partial = reader |> put_req_header("range", range) |> get(url)
        length = last_byte - first + 1
        assert response(partial, 206) == binary_part(bytes, first, length)

        assert get_resp_header(partial, "content-range") == [
                 "bytes #{first}-#{last_byte}/#{size}"
               ]

        assert get_resp_header(partial, "content-length") == [to_string(length)]
        assert get_resp_header(partial, "etag") == [etag]
      end

      invalid_offset = reader |> put_req_header("range", "bytes=#{size}-") |> get(url)
      assert invalid_offset.status == 416
      assert get_resp_header(invalid_offset, "content-range") == ["bytes */#{size}"]
    end

    test "malformed and unsupported ranges return the full representation", %{
      reader: reader,
      url: url,
      bytes: bytes
    } do
      for range <- ["bytes=invalid", "bytes=4-1", "bytes=0-0,2-3", "items=0-1"] do
        full = reader |> put_req_header("range", range) |> get(url)
        assert response(full, 200) == bytes
        assert get_resp_header(full, "content-range") == []
      end
    end

    test "If-Range requires the current strong ETag to resume", %{
      reader: reader,
      url: url,
      bytes: bytes,
      etag: etag
    } do
      resumed = put_req_header(reader, "range", "bytes=1-")
      matched = resumed |> put_req_header("if-range", etag) |> get(url)
      assert response(matched, 206) == binary_part(bytes, 1, byte_size(bytes) - 1)

      for validator <- [~s("stale"), "W/" <> etag] do
        full = resumed |> put_req_header("if-range", validator) |> get(url)
        assert response(full, 200) == bytes
        assert get_resp_header(full, "content-range") == []
        assert get_resp_header(full, "content-length") == [to_string(byte_size(bytes))]
        assert get_resp_header(full, "etag") == [etag]
      end
    end

    test "range requests require read access and a digest selected for the marketplace", %{
      conn: conn,
      reader: reader,
      url: url,
      market: market
    } do
      assert conn |> put_req_header("range", "bytes=0-0") |> get(url) |> response(401)

      {:ok, _} = Marketplaces.update(market, %{release_ids: []})
      denied = reader |> put_req_header("range", "bytes=0-0") |> get(url)
      assert %{"error" => %{"code" => "not_found"}} = json_response(denied, 404)
      assert get_resp_header(denied, "content-range") == []
      assert get_resp_header(denied, "etag") == []
    end
  end

  test "marketplace pins immediately distribute candidates while global stable stays independent",
       %{
         conn: conn
       } do
    stable = candidate("tools", "global stable") |> publish()
    chosen = candidate("tools", "selected candidate")
    hidden = candidate("private", "other market only")
    {:ok, market} = Marketplaces.create(%{slug: "team", release_ids: [chosen.id]})
    {:ok, _} = Marketplaces.create(%{slug: "other", release_ids: [hidden.id]})

    for agent <- ["sigma", "synapsis"] do
      base = "/marketplaces/team/#{agent}/plugin-protocol/v1"

      assert %{"data" => [descriptor], "next_cursor" => nil} =
               conn |> get(base <> "/catalog") |> json_response(200)

      assert descriptor["release_id"] == chosen.id
      assert %{"published_at" => nil} = descriptor

      assert descriptor["artifact_url"] ==
               "/marketplaces/team/plugin-protocol/v1/artifacts/" <> chosen.artifact_digest

      assert conn
             |> get(base <> "/resolve", %{plugin_id: chosen.plugin_id, release_id: chosen.id})
             |> json_response(200) == descriptor

      assert conn |> get(base <> "/resolve", %{plugin_id: chosen.plugin_id}) |> json_response(200) ==
               descriptor

      bytes = conn |> get(descriptor["artifact_url"]) |> response(200)
      assert Archive.digest(bytes) == chosen.artifact_digest
      assert {:ok, %{"assets/example" => "selected candidate"}} = Archive.unpack(bytes)

      assert conn
             |> put_req_header("if-none-match", ~s("#{chosen.artifact_digest}"))
             |> get(descriptor["artifact_url"])
             |> response(304)

      for denied <- [stable, hidden] do
        assert conn
               |> get(base <> "/resolve", %{plugin_id: denied.plugin_id, release_id: denied.id})
               |> response(404)

        assert conn |> get(base <> "/artifacts/" <> denied.artifact_digest) |> response(404)
      end

      assert conn
             |> get(
               "/marketplaces/other/#{agent}/plugin-protocol/v1/artifacts/" <>
                 chosen.artifact_digest
             )
             |> response(404)
    end

    global = "/plugin-protocol/v1"
    assert %{"data" => [global_release]} = conn |> get(global <> "/catalog") |> json_response(200)
    assert global_release["release_id"] == stable.id

    assert conn
           |> get(global <> "/resolve", %{plugin_id: chosen.plugin_id, release_id: chosen.id})
           |> response(404)

    assert conn |> get(global <> "/artifacts/" <> chosen.artifact_digest) |> response(404)
    assert conn |> get(global <> "/artifacts/" <> stable.artifact_digest) |> response(200)
    refute Plugins.get_release(chosen.id).published_at

    assert {:ok, replaced} = Marketplaces.update(market, %{release_ids: [stable.id]})

    for agent <- ["sigma", "synapsis"] do
      base = "/marketplaces/team/#{agent}/plugin-protocol/v1"
      assert conn |> get(base <> "/artifacts/" <> stable.artifact_digest) |> response(200)

      assert conn
             |> put_req_header("if-none-match", ~s("#{chosen.artifact_digest}"))
             |> get(base <> "/artifacts/" <> chosen.artifact_digest)
             |> response(404)
    end

    assert {:ok, _} = Marketplaces.update(replaced, %{release_ids: []})

    assert conn
           |> get("/marketplaces/team/sigma/plugin-protocol/v1/catalog")
           |> json_response(200) == %{"data" => [], "next_cursor" => nil}

    assert conn
           |> get(
             "/marketplaces/team/sigma/plugin-protocol/v1/artifacts/" <> stable.artifact_digest
           )
           |> response(404)

    assert {:ok, _} = Marketplaces.delete(market)
    assert conn |> get("/marketplaces/team/sigma/plugin-protocol/v1/catalog") |> response(404)
  end

  test "Synapsis descriptors use the pinned release name after a rename", %{conn: conn} do
    attrs = %{identity: "source:fixed/plugin"}
    original = candidate("original", "v1", attrs)
    renamed = candidate("renamed", "v2", attrs)
    assert original.plugin_id == renamed.plugin_id
    {:ok, _} = Marketplaces.create(%{slug: "stable", release_ids: [original.id]})
    {:ok, _} = Marketplaces.create(%{slug: "preview", release_ids: [renamed.id]})

    for {slug, release, name} <- [
          {"stable", original, "original"},
          {"preview", renamed, "renamed"}
        ] do
      base = "/marketplaces/#{slug}/synapsis/plugin-protocol/v1"
      assert %{"data" => [descriptor]} = conn |> get(base <> "/catalog") |> json_response(200)
      assert %{"name" => ^name, "manifest" => %{"name" => ^name}} = descriptor
      assert descriptor["release_id"] == release.id

      assert conn
             |> get(base <> "/resolve", %{plugin_id: original.plugin_id, release_id: release.id})
             |> json_response(200) == descriptor

      bytes = conn |> get(descriptor["artifact_url"]) |> response(200)
      assert Archive.digest(bytes) == descriptor["artifact_digest"]
      assert {:ok, %{"plugin.json" => manifest}} = Archive.unpack(bytes)
      assert Formata.JSON.decode!(manifest)["name"] == name
    end
  end

  test "invalid selections leave the previous marketplace intact" do
    one = candidate("tools", "one") |> publish()
    other_version = candidate("tools", "two") |> publish()
    {:ok, market} = Marketplaces.create(%{slug: "team", release_ids: [one.id]})

    for ids <- [
          [one.id, other_version.id],
          [one.id, Ecto.UUID.generate()],
          [one.id, one.id],
          ["bad-id"]
        ] do
      assert {:error, %Ecto.Changeset{}} = Marketplaces.update(market, %{release_ids: ids})
      assert {:ok, [%{release_id: selected}]} = Marketplaces.catalog("team")
      assert selected == one.id
    end

    assert {:error, %Ecto.Changeset{}} = Marketplaces.create(%{slug: "team"})
    assert {:error, %Ecto.Changeset{}} = Marketplaces.create(%{slug: "not a slug"})

    assert {:ok, edited} =
             Marketplaces.update(market, %{slug: "rename", release_ids: [other_version.id]})

    assert edited.slug == "team"
    assert [%{slug: "backplane", release_ids: []}, %{slug: "team"} = listed] = Marketplaces.list()
    assert listed.release_ids == [other_version.id]
  end

  test "same-name pins distribute the preferred available source across catalog, resolve and artifacts",
       %{conn: conn} do
    {:ok, upstream} = Plugins.create_source(%{name: "Team", url: "https://github.com/team/tools"})
    local = candidate("tools", "local archive") |> publish()

    remote =
      candidate("tools", "upstream archive", %{source_id: upstream.id, publisher: "Team"})
      |> publish()

    {:ok, market} = Marketplaces.create(%{slug: "team", release_ids: [remote.id, local.id]})
    base = "/marketplaces/team/plugin-protocol/v1"

    check = fn winner, loser ->
      assert %{"data" => [descriptor]} = conn |> get(base <> "/catalog") |> json_response(200)
      assert descriptor["release_id"] == winner.id

      assert conn |> get(base <> "/resolve", %{plugin_id: winner.plugin_id}) |> json_response(200) ==
               descriptor

      assert conn |> get(base <> "/resolve", %{plugin_id: loser.plugin_id}) |> response(404)
      assert conn |> get(descriptor["artifact_url"]) |> response(200) == winner.artifact
      assert conn |> get(base <> "/artifacts/" <> loser.artifact_digest) |> response(404)

      assert {:error, :not_found} =
               Marketplaces.artifact_by_digest("team", winner.artifact_digest, loser.id)

      assert {:ok, _, [export]} = Plugins.Codex.snapshot()
      assert export.release_id == winner.id
    end

    check.(local, remote)
    {:ok, upstream} = Plugins.update_source(upstream, %{priority: 0})
    check.(remote, local)
    {:ok, _} = Plugins.set_enabled(remote.plugin_id, false)
    check.(local, remote)
    assert {:error, %Ecto.Changeset{}} = Marketplaces.update(market, %{release_ids: [remote.id]})
    {:ok, _} = Plugins.set_enabled(remote.plugin_id, true)
    {:ok, _} = Plugins.delete_source(upstream)
    check.(local, remote)
  end

  test "Git reads and registry downloads use plugin read authorization", %{conn: conn} do
    item = candidate("tools", "readable market candidate")
    {:ok, _} = Marketplaces.create(%{slug: "team", release_ids: [item.id]})
    {:ok, _, token} = Clients.issue_client(%{name: "reader", scopes: ["plugin::read"]})
    {:ok, _, other} = Clients.issue_client(%{name: "other", scopes: ["skill::read"]})
    reader = put_req_header(conn, "authorization", "Bearer " <> token)
    other = put_req_header(conn, "authorization", "Bearer " <> other)

    base = "/marketplaces/team"
    refs = base <> "/info/refs?service=git-upload-pack"
    assert conn |> get(refs) |> response(401)
    assert other |> get(refs) |> response(403)

    adv =
      reader
      |> put_req_header("accept", "application/x-git-upload-pack-advertisement")
      |> get(refs)

    assert get_resp_header(adv, "content-type") == [
             "application/x-git-upload-pack-advertisement"
           ]

    assert <<"001e# service=git-upload-pack\n0000", _::binary>> = response(adv, 200)
    [_, head] = Regex.run(~r/([0-9a-f]{40}) HEAD/, adv.resp_body)
    request = "0032want " <> head <> "\n00000009done\n"

    for {client, status} <- [{conn, 401}, {other, 403}] do
      assert client
             |> put_req_header("content-type", "application/x-git-upload-pack-request")
             |> post(base <> "/git-upload-pack", request)
             |> response(status)
    end

    assert <<"0008NAK\nPACK", _::binary>> =
             reader
             |> put_req_header("content-type", "application/x-git-upload-pack-request")
             |> post(base <> "/git-upload-pack", request)
             |> response(200)

    assert reader |> get(base <> "/info/refs?service=git-receive-pack") |> response(404)

    for client <- ~w(codex cursor) do
      legacy = "/marketplaces/team/#{client}.git"
      legacy_refs = legacy <> "/info/refs?service=git-upload-pack"
      assert conn |> get(legacy_refs) |> response(401)
      assert reader |> get(legacy_refs) |> redirected_to(308) == refs

      assert reader
             |> put_req_header("content-type", "application/x-git-upload-pack-request")
             |> post(legacy <> "/git-upload-pack", request)
             |> redirected_to(308) == base <> "/git-upload-pack"
    end

    for path <- [
          "catalog",
          "resolve?plugin_id=" <> item.plugin_id,
          "artifacts/" <> item.artifact_digest
        ] do
      url = "/marketplaces/team/sigma/plugin-protocol/v1/" <> path
      assert conn |> get(url) |> response(401)
      assert other |> get(url) |> response(403)
      assert reader |> get(url) |> response(200)

      canonical = "/marketplaces/team/plugin-protocol/v1/" <> path
      assert conn |> get(canonical) |> response(401)
      assert other |> get(canonical) |> response(403)
      assert reader |> get(canonical) |> response(200)
    end
  end

  test "published marketplace reads follow client authentication bypass", %{conn: conn} do
    {:ok, _, _} = Clients.issue_client(%{name: "market-reader", scopes: ["plugin::read"]})
    refs = "/marketplaces/backplane/info/refs?service=git-upload-pack"
    assert conn |> get(refs) |> response(401)
    assert conn |> get("/plugin-protocol/v1/catalog") |> response(401)

    set_client_auth_bypass(true)

    adv = conn |> get(refs)
    assert <<"001e# service=git-upload-pack\n0000", _::binary>> = response(adv, 200)
    [_, head] = Regex.run(~r/([0-9a-f]{40}) HEAD/, adv.resp_body)
    request = "0032want " <> head <> "\n00000009done\n"

    assert <<"0008NAK\nPACK", _::binary>> =
             conn
             |> put_req_header("authorization", "Bearer placeholder")
             |> put_req_header("content-type", "application/x-git-upload-pack-request")
             |> post("/marketplaces/backplane/git-upload-pack", request)
             |> response(200)

    assert conn |> get("/marketplaces/backplane/plugin-protocol/v1/catalog") |> json_response(200)
    assert conn |> get("/plugin-protocol/v1/catalog") |> response(401)
  end

  defp set_client_auth_bypass(enabled) do
    Repo.insert!(
      %Setting{
        key: Clients.auth_bypass_key(),
        value: %{"v" => enabled},
        value_type: "boolean"
      },
      on_conflict: {:replace, [:value]},
      conflict_target: :key
    )
  end
end
