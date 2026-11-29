defmodule Backplane.Auth.Federation do
  @moduledoc "Browser-bound external login and account linking."

  import Ecto.Query

  alias Backplane.Accounts, as: ProviderConfig
  alias Backplane.Accounts.AuthProvider

  alias Backplane.Auth.{
    Accounts,
    Audit,
    Authentication,
    Identities,
    Lifecycle,
    Policy,
    Transactions
  }

  alias Backplane.Auth.Federation.Provider
  alias Backplane.Auth.Schemas.{FederationAttempt, Identity, LoginTransaction, Session, User}
  alias Backplane.Repo
  alias Backplane.Settings.Encryption
  alias Backplane.WebOrigins

  @provider_names %{"github" => "GitHub", "google" => "Google", "apple" => "Apple"}

  def providers do
    for provider <- ProviderConfig.list_auth_providers(),
        match?({:ok, _secret}, Provider.prepare(provider)) do
      %{slug: provider.slug, name: @provider_names[provider.slug]}
    end
  end

  def start(slug, binding, login_token) when is_binary(binding) and is_binary(login_token) do
    with {:ok, %LoginTransaction{stage: "pending"} = login} <-
           Transactions.lookup(LoginTransaction, login_token, binding) do
      purpose = if login.session_id, do: "reauth", else: "login"

      begin_attempt(
        slug,
        binding,
        %{
          purpose: purpose,
          user_id: login.user_id,
          session_id: login.session_id,
          expires_at: login.expires_at
        },
        %{login_token: login_token}
      )
    else
      _ -> {:error, :invalid_transaction}
    end
  end

  def start(_slug, _binding, _login_token), do: {:error, :invalid_transaction}

  def start_link(slug, binding, %Session{} = session, %User{} = user) do
    if Authentication.recent_for?(user, session) do
      begin_attempt(
        slug,
        binding,
        %{
          purpose: "link",
          user_id: user.id,
          session_id: session.id,
          expires_at: DateTime.add(DateTime.utc_now(), Policy.seconds(:transaction))
        },
        %{}
      )
    else
      {:error, :reauthentication_required}
    end
  end

  def callback(slug, params, binding) when slug in ["github", "google", "apple"] do
    with %{"state" => state} when is_binary(state) and byte_size(state) == 43 <- params,
         {:ok, attempt} <- take_callback(slug, state, binding),
         {:ok, claims, payload} <- exchange(attempt, params),
         {:ok, handle} <- save_continuation(attempt, claims, payload) do
      {:ok, handle}
    else
      {:error, :provider_cancelled} -> {:error, :provider_cancelled}
      _ -> {:error, :invalid_callback}
    end
  end

  def callback(_slug, _params, _binding), do: {:error, :invalid_callback}

  def resume(handle, binding, session, attrs)
      when is_binary(handle) and byte_size(handle) == 43 and is_binary(binding) do
    Repo.transact(fn ->
      with %FederationAttempt{} = attempt <- continuation(handle, binding, "callback"),
           {:ok, provider} <- current_provider(attempt, true),
           :ok <- match_session(attempt, session),
           {:ok, %{"identity" => claims} = payload} <- decrypt(attempt.payload) do
        apply_identity(attempt, provider, claims, payload, session, binding, attrs)
      else
        _ -> {:error, :invalid_callback}
      end
    end)
    |> unwrap()
  end

  def resume(_handle, _binding, _session, _attrs), do: {:error, :invalid_callback}

  def onboarding(handle, binding)
      when is_binary(handle) and byte_size(handle) == 43 and is_binary(binding) do
    with %FederationAttempt{} = attempt <- continuation(handle, binding, "onboarding", false),
         {:ok, _provider} <- current_provider(attempt),
         {:ok, %{"identity" => claims}} <- decrypt(attempt.payload) do
      {:ok, %{provider_email: claims["email"]}}
    else
      _ -> {:error, :invalid_callback}
    end
  end

  def onboarding(_handle, _binding), do: {:error, :invalid_callback}

  def send_onboarding_email(handle, binding, email) when is_binary(email) do
    with {:ok, %{provider_email: nil}} <- onboarding(handle, binding) do
      Lifecycle.start_external_email(email, handle)
    else
      _ -> {:error, :invalid_callback}
    end
  end

  def send_onboarding_email(_handle, _binding, _email), do: {:error, :invalid_callback}

  def finish_onboarding(handle, binding, verification, invite, attrs)
      when is_binary(handle) and byte_size(handle) == 43 and is_binary(binding) do
    Repo.transact(fn ->
      with %FederationAttempt{} = attempt <- continuation(handle, binding, "onboarding"),
           {:ok, provider} <- current_provider(attempt, true),
           {:ok, %{"identity" => claims, "login_token" => token}} <- decrypt(attempt.payload),
           {:ok, %LoginTransaction{stage: "pending"}} <-
             Transactions.lookup(LoginTransaction, token, binding, true),
           {:ok, email} <- onboarding_email(claims, verification, handle),
           true <- Provider.email_allowed?(provider, email),
           {:ok, user} <- Lifecycle.admit_external(email, claims["name"], invite),
           {:ok, identity} <- Identities.link(user, provider, identity_attrs(claims)) do
        Audit.record("identity.linked", user, %{
          target_type: "auth_identity",
          target_id: identity.id
        })

        case Authentication.federated(token, binding, user, provider.slug, attrs) do
          {:error, _reason} = error ->
            error

          result ->
            Repo.delete!(attempt)
            {:ok, result}
        end
      else
        nil -> {:error, :invalid_callback}
        {:error, reason} -> {:error, reason}
        _ -> {:error, :identity_unavailable}
      end
    end)
    |> unwrap()
  end

  def finish_onboarding(_handle, _binding, _verification, _invite, _attrs),
    do: {:error, :invalid_callback}

  defp onboarding_email(%{"email" => email}, _verification, _handle) when is_binary(email),
    do: {:ok, email}

  defp onboarding_email(_claims, verification, handle) when is_binary(verification),
    do: Lifecycle.external_email(verification, handle)

  defp onboarding_email(_claims, _verification, _handle), do: {:error, :verification_required}

  def unlink(%User{} = user, %Session{} = session, id) do
    Repo.transact(fn ->
      case Accounts.lock_user!(user.id) do
        %User{active: true} = current ->
          if Authentication.recent_for?(current, session) do
            with {:ok, identity} <- Identities.unlink(current, id) do
              Audit.record("identity.unlinked", current, %{
                target_type: "auth_identity",
                target_id: identity.id
              })

              {:ok, identity}
            end
          else
            {:error, :reauthentication_required}
          end

        _ ->
          {:error, :not_found}
      end
    end)
  end

  def cleanup do
    expiry = DateTime.utc_now()

    expired =
      from attempt in FederationAttempt,
        where: attempt.expires_at <= ^expiry,
        order_by: [attempt.expires_at, attempt.id],
        limit: 2_000,
        lock: "FOR UPDATE SKIP LOCKED",
        select: attempt.id

    Repo.delete_all(from attempt in FederationAttempt, where: attempt.id in subquery(expired))
  end

  defp begin_attempt(slug, binding, attrs, payload) do
    with %AuthProvider{} = provider <- ProviderConfig.get_auth_provider_by_slug(slug),
         {:ok, _secret} <- Provider.prepare(provider) do
      state = Transactions.random()
      nonce = Transactions.random()
      verifier = Transactions.random()
      redirect = WebOrigins.api_url("/login/providers/#{provider.slug}/callback")

      fields = %{
        provider_id: provider.id,
        provider_revision: provider.updated_at,
        state_digest: Transactions.digest(state),
        browser_binding: Transactions.digest(binding),
        nonce: nonce,
        payload: encrypt(Map.put(payload, :verifier, verifier)),
        stage: "pending"
      }

      with {:ok, _attempt} <- Repo.insert(struct!(FederationAttempt, Map.merge(attrs, fields))) do
        {:ok, Provider.authorization_url(provider, redirect, state, nonce, verifier)}
      end
    else
      _ -> {:error, :provider_unavailable}
    end
  end

  defp take_callback(slug, token, binding) do
    digest = Transactions.digest(token)
    now = DateTime.utc_now()

    Repo.transact(fn ->
      attempt =
        from(a in FederationAttempt,
          join: p in assoc(a, :provider),
          where:
            a.state_digest == ^digest and a.stage == "pending" and a.expires_at > ^now and
              p.slug == ^slug,
          preload: [provider: p],
          lock: "FOR UPDATE OF a0"
        )
        |> Repo.one()

      case attempt do
        %FederationAttempt{} = record ->
          if slug == "apple" or binding_matches?(record, binding) do
            Repo.update(Ecto.Changeset.change(record, stage: "exchanging"))
          else
            {:error, :invalid_callback}
          end

        nil ->
          {:error, :invalid_callback}
      end
    end)
  end

  defp binding_matches?(attempt, binding) when is_binary(binding) do
    Plug.Crypto.secure_compare(attempt.browser_binding, Transactions.digest(binding))
  end

  defp binding_matches?(_attempt, _binding), do: false

  defp exchange(_attempt, %{"error" => _error}), do: {:error, :provider_cancelled}

  defp exchange(attempt, %{"code" => code} = params)
       when is_binary(code) and byte_size(code) in 1..4_096 do
    with {:ok, provider} <- current_provider(attempt),
         {:ok, %{"verifier" => verifier} = payload} <- decrypt(attempt.payload),
         redirect = WebOrigins.api_url("/login/providers/#{provider.slug}/callback"),
         {:ok, claims} <-
           Provider.exchange(provider, code, redirect, attempt.nonce, verifier, params["user"]) do
      {:ok, claims, Map.delete(payload, "verifier")}
    end
  end

  defp exchange(_attempt, _params), do: {:error, :invalid_callback}

  defp save_continuation(attempt, claims, payload) do
    handle = Transactions.random()
    digest = Transactions.digest(handle)
    encrypted = encrypt(Map.put(payload, "identity", claims))

    case Repo.update(
           Ecto.Changeset.change(attempt,
             stage: "callback",
             continuation_digest: digest,
             payload: encrypted
           )
         ) do
      {:ok, _} -> {:ok, handle}
      {:error, _} -> {:error, :invalid_callback}
    end
  rescue
    Ecto.StaleEntryError -> {:error, :invalid_callback}
  end

  defp continuation(handle, binding, stage, lock? \\ true) do
    digest = Transactions.digest(handle)
    browser = Transactions.digest(binding)
    now = DateTime.utc_now()

    query =
      from attempt in FederationAttempt,
        where:
          attempt.continuation_digest == ^digest and attempt.browser_binding == ^browser and
            attempt.stage == ^stage and attempt.expires_at > ^now

    Repo.one(if lock?, do: lock(query, "FOR UPDATE"), else: query)
  end

  defp current_provider(attempt, lock? \\ false) do
    query = from provider in AuthProvider, where: provider.id == ^attempt.provider_id

    case Repo.one(if lock?, do: lock(query, "FOR SHARE"), else: query) do
      %AuthProvider{enabled: true, updated_at: revision} = provider
      when revision == attempt.provider_revision ->
        {:ok, provider}

      _ ->
        {:error, :provider_unavailable}
    end
  end

  defp match_session(%{session_id: nil}, _session), do: :ok
  defp match_session(%{session_id: id}, %Session{id: id}), do: :ok
  defp match_session(_attempt, _session), do: {:error, :invalid_transaction}

  defp apply_identity(
         %{purpose: "link"} = attempt,
         provider,
         claims,
         _payload,
         session,
         _binding,
         _attrs
       ) do
    outcome =
      with %User{active: true} = user <- Accounts.lock_user!(attempt.user_id),
           true <- Authentication.recent_for?(user, session),
           true <- Provider.email_allowed?(provider, claims["email"] || user.email),
           {:ok, identity} <- Identities.link(user, provider, identity_attrs(claims)) do
        Audit.record("identity.linked", user, %{
          target_type: "auth_identity",
          target_id: identity.id
        })

        :linked
      else
        _ -> {:link_error, :identity_unavailable}
      end

    Repo.delete!(attempt)
    {:ok, outcome}
  end

  defp apply_identity(attempt, provider, claims, payload, _session, binding, attrs) do
    case Identities.get_by_subject(claims["issuer"], claims["subject"]) do
      %Identity{user: %User{} = user} ->
        result = authenticate_existing(attempt, provider, claims, payload, binding, attrs, user)
        Repo.delete!(attempt)
        {:ok, result}

      nil when attempt.purpose == "login" ->
        route_onboarding(attempt, payload)

      nil ->
        Repo.delete!(attempt)
        {:ok, {:error, :identity_unavailable}}
    end
  end

  defp authenticate_existing(attempt, provider, claims, payload, binding, attrs, owner) do
    with {:ok, %LoginTransaction{stage: "pending"}} <-
           Transactions.lookup(LoginTransaction, payload["login_token"], binding, true),
         %User{active: true} = user <- Accounts.lock_user!(owner.id),
         %Identity{user_id: owner_id} <-
           Identities.get_by_subject(claims["issuer"], claims["subject"]),
         true <- owner_id == user.id,
         true <- is_nil(attempt.user_id) or attempt.user_id == user.id,
         true <- Provider.email_allowed?(provider, claims["email"] || user.email) do
      Authentication.federated(payload["login_token"], binding, user, provider.slug, attrs)
    else
      _ -> {:error, :identity_unavailable}
    end
  end

  defp route_onboarding(attempt, payload) do
    handle = Transactions.random()

    Repo.update!(
      Ecto.Changeset.change(attempt,
        stage: "onboarding",
        continuation_digest: Transactions.digest(handle),
        payload: encrypt(payload)
      )
    )

    {:ok, {:onboarding, handle}}
  end

  defp identity_attrs(claims) do
    Map.new(~w(issuer subject email name verification_source)a, &{&1, claims[Atom.to_string(&1)]})
  end

  defp encrypt(payload), do: payload |> Formata.JSON.encode!() |> Encryption.encrypt()

  defp decrypt(encrypted) do
    with {:ok, json} <- Encryption.decrypt(encrypted), do: Formata.JSON.decode(json)
  end

  defp unwrap({:ok, result}), do: result
  defp unwrap(error), do: error
end
