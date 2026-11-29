defmodule Backplane.LLM.Titles.CredentialSnapshotTest do
  use ExUnit.Case, async: true

  alias Backplane.LLM.{CredentialPlug, Provider, ProviderApi}
  alias Backplane.Settings.{Credential, Encryption}

  test "native keyed surfaces use protected headers from one verified snapshot" do
    credential = %Credential{
      name: "titles-key",
      encrypted_value: Encryption.encrypt("snapshot-secret")
    }

    provider = %Provider{
      credential: credential.name,
      preset_key: "anthropic",
      default_headers: %{
        "Authorization" => "untrusted",
        "X-Api-Key" => "untrusted",
        "x-default" => "provider"
      }
    }

    api = %ProviderApi{default_headers: %{"x-default" => "api", "X-API-KEY" => "untrusted"}}

    assert {:ok, headers} =
             CredentialPlug.build_api_key_auth_headers(provider, credential, :anthropic, api)

    headers = Map.new(headers)
    assert headers["x-api-key"] == "snapshot-secret"
    assert headers["anthropic-version"] == "2023-06-01"
    assert headers["x-default"] == "api"
    refute headers["authorization"]

    assert {:ok, headers} = CredentialPlug.build_responses_auth_headers(provider, credential, api)
    assert Map.new(headers)["authorization"] == "Bearer snapshot-secret"
  end

  test "OAuth and unrelated snapshots fail without decryption or refresh" do
    provider = %Provider{credential: "titles-key"}

    oauth = %Credential{
      name: "titles-key",
      metadata: %{"auth_type" => "openai_oauth"},
      encrypted_value: <<>>
    }

    unrelated = %Credential{name: "another-key", encrypted_value: <<>>}

    for credential <- [oauth, unrelated] do
      assert {:error, :unsupported_credential} =
               CredentialPlug.build_api_key_auth_headers(provider, credential, :openai)

      assert {:error, :responses_lifecycle_unsupported} =
               CredentialPlug.build_responses_auth_headers(provider, credential)
    end
  end
end
