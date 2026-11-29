defmodule Backplane.Auth.Transactions do
  @moduledoc "Browser-bound expiring handles for login and downstream authorization."
  import Ecto.Query
  alias Backplane.Auth.Schemas.{AuthorizationTransaction, LoginTransaction}
  alias Backplane.Repo

  def new(schema, binding, attrs) when is_binary(binding) do
    token = random()

    record =
      struct!(
        schema,
        Map.merge(attrs, %{
          digest: digest(token),
          binding: digest(binding),
          expires_at:
            DateTime.add(DateTime.utc_now(), Backplane.Auth.Policy.seconds(:transaction))
        })
      )

    with {:ok, _} <- Repo.insert(record), do: {:ok, token}
  end

  def lookup(schema, token, binding, lock \\ false)

  def lookup(schema, token, binding, lock)
      when is_binary(token) and byte_size(token) == 43 and is_binary(binding) do
    q =
      from t in schema,
        where:
          t.digest == ^digest(token) and t.binding == ^digest(binding) and
            t.expires_at > ^DateTime.utc_now()

    case Repo.one(if lock, do: lock(q, "FOR UPDATE"), else: q) do
      nil -> {:error, :invalid_transaction}
      record -> {:ok, record}
    end
  end

  def lookup(_, _, _, _), do: {:error, :invalid_transaction}

  def connect(nil, _user, _session), do: nil

  def connect(id, user, session) do
    token = random()

    q =
      from a in AuthorizationTransaction,
        where: a.id == ^id and is_nil(a.session_id) and a.expires_at > ^DateTime.utc_now()

    case Repo.update_all(q,
           set: [digest: digest(token), user_id: user.id, session_id: session.id]
         ) do
      {1, _} -> token
      _ -> Repo.rollback(:invalid_transaction)
    end
  end

  def cleanup do
    now = DateTime.utc_now()

    Enum.each([LoginTransaction, AuthorizationTransaction], fn schema ->
      expired =
        from t in schema,
          where: t.expires_at <= ^now,
          order_by: t.expires_at,
          limit: 2000,
          select: t.id

      Repo.delete_all(from t in schema, where: t.id in subquery(expired))
    end)
  end

  def random, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  def digest(value), do: :crypto.hash(:sha256, value)
end
