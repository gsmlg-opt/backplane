# credo:disable-for-this-file Credo.Check.Warning.SpecWithStruct
defmodule Backplane.Oauth.Authorization.Code do
  @moduledoc """
  Check against given params and return the corresponding code
  """

  alias Backplane.Oauth.CodesAdapter
  alias Backplane.Oauth.Client
  alias Backplane.Oauth.Config
  alias Backplane.Oauth.Error
  alias Backplane.Oauth.Token

  @doc """
  Authorize the code corresponding to the given params.

  ## Examples
      iex> authorize(value: "value", redirect_uri: "redirect_uri")
      {:ok, %Backplane.Oauth.Token{...}}
  """
  @spec authorize(%{
          value: String.t(),
          redirect_uri: String.t(),
          client: Client.t(),
          code_verifier: String.t()
        }) ::
          {:error,
           %Error{
             :error => :invalid_grant | :invalid_request,
             :error_description => String.t(),
             :format => nil,
             :redirect_uri => nil,
             :status => :bad_request
           }}
          | {:ok, Token.t()}
  def authorize(%{
        value: value,
        redirect_uri: redirect_uri,
        client: %Client{id: client_id} = client,
        code_verifier: code_verifier
      }) do
    with %Token{client: %Client{id: ^client_id}} = token <-
           CodesAdapter.get_by(value: value, redirect_uri: redirect_uri),
         :ok <- check_code_challenge(client, token, code_verifier),
         :ok <- Token.ensure_valid(token) do
      {:ok, token}
    else
      {:error, :invalid_code_verifier} ->
        {:error,
         %Error{
           status: :bad_request,
           error: :invalid_request,
           error_description: "Code verifier is invalid."
         }}

      _ ->
        {:error,
         %Error{
           status: :bad_request,
           error: :invalid_grant,
           error_description: "Given authorization code is invalid, revoked, or expired."
         }}
    end
  end

  defp check_code_challenge(client, token, verifier) do
    cond do
      Config.require_s256_pkce?() and token.code_challenge_method != "S256" ->
        {:error, :invalid_code_verifier}

      Config.require_s256_pkce?() or client.pkce ->
        verify_challenge(token, verifier)

      true ->
        :ok
    end
  end

  defp verify_challenge(%Token{code_challenge_method: "plain"} = token, verifier)
       when is_binary(verifier) do
    compare_challenge(token, verifier)
  end

  defp verify_challenge(%Token{code_challenge_method: "S256"} = token, verifier)
       when is_binary(verifier) do
    compare_challenge(
      token,
      :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
    )
  end

  defp verify_challenge(_token, _verifier), do: {:error, :invalid_code_verifier}

  defp compare_challenge(%Token{code_challenge_hash: expected}, challenge)
       when is_binary(expected) do
    if Plug.Crypto.secure_compare(Token.hash(challenge), expected),
      do: :ok,
      else: {:error, :invalid_code_verifier}
  end

  defp compare_challenge(_token, _challenge), do: {:error, :invalid_code_verifier}
end
