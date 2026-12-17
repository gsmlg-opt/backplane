defmodule Backplane.Memory.Embedding.Client do
  @moduledoc """
  Embeds text through the Backplane LLM proxy.

  :document mode — plain text for storage
  :query mode — prepends retrieval instruction for asymmetric search quality
  """

  @query_instruction "Instruct: Retrieve semantically similar text: Query: "
  # pgvector stores at most 16,000 finite, single-precision values.
  @max_dimensions 16_000
  @max_float32 3.4028234663852886e38

  def max_dimensions, do: @max_dimensions

  @doc "Retrieval instruction prefix used in query mode."
  def query_instruction, do: @query_instruction

  @doc "Returns true when an embedding model is configured."
  def configured?(opts \\ []), do: not is_nil(model(opts))

  @doc "Resolved embedding model, or nil when vector search is not configured."
  def model(opts \\ []) do
    opts
    |> Keyword.get(:model)
    |> Kernel.||(settings_model())
    |> Kernel.||(Application.get_env(:backplane_memory, :embed_model))
    |> normalize_model()
  end

  @spec embed([String.t()], :query | :document, keyword()) ::
          {:ok, [[float()]]} | {:error, term()}
  def embed(texts, mode, opts \\ []) when mode in [:query, :document] do
    with :ok <- validate_inputs(texts, mode),
         :ok <- validate_dimensions(opts[:dimensions]) do
      case model(opts) do
        nil -> {:error, :embedding_model_not_configured}
        model -> do_embed(texts, mode, model, opts)
      end
    end
  end

  defp validate_dimensions(nil), do: :ok
  defp validate_dimensions(n) when n in 1..@max_dimensions, do: :ok
  defp validate_dimensions(_), do: {:error, :invalid_embedding_dimensions}

  defp validate_inputs(texts, mode) when is_list(texts) and length(texts) in 1..50 do
    valid? =
      Enum.all?(texts, fn text ->
        is_binary(text) and String.valid?(text) and String.trim(text) != ""
      end)

    if valid? and Enum.reduce(prepare_inputs(texts, mode), 0, &(byte_size(&1) + &2)) <= 80_000,
      do: :ok,
      else: {:error, :invalid_embedding_input}
  end

  defp validate_inputs(_texts, _mode), do: {:error, :invalid_embedding_input}

  defp do_embed(texts, mode, model, opts) do
    inputs = prepare_inputs(texts, mode)

    http_options =
      Keyword.get_lazy(opts, :http_options, fn ->
        Application.get_env(:backplane_memory, :embedding_http_options, [])
      end)

    body = %{model: model, input: inputs, encoding_format: "float"}
    dimensions = opts[:dimensions]

    request_opts =
      [
        headers: [
          {"x-backplane-memory-origin", "embedding"},
          {"x-backplane-memory-capture", "skip"}
        ],
        json: if(dimensions, do: Map.put(body, :dimensions, dimensions), else: body),
        receive_timeout: 10_000,
        retry: false
      ] ++ http_options

    request(request_opts, length(texts), dimensions)
  end

  defp request(request_opts, count, dimensions) do
    case Backplane.Memory.LLM.Client.post(:embedding, request_opts) do
      {:ok, %{status: 200, body: %{"data" => data}}} ->
        validate_vectors(data, count, dimensions)

      {:ok, %{status: 200}} ->
        {:error, :invalid_embedding_response}

      {:ok, %{status: status}} ->
        {:error, {:llm_proxy_error, status}}

      {:error, reason} ->
        {:error, {:http_error, reason}}
    end
  end

  defp validate_vectors([%{"embedding" => first} | _] = data, count, requested)
       when is_list(first) and length(data) == count and length(first) in 1..@max_dimensions do
    size = length(first)

    if Enum.all?(data, &valid_vector_row?(&1, size)) and
         Enum.sort(Enum.map(data, & &1["index"])) == Enum.to_list(0..(count - 1)) do
      if requested && requested != size do
        {:error, {:embedding_dimensions_mismatch, requested, size}}
      else
        {:ok, data |> Enum.sort_by(& &1["index"]) |> Enum.map(& &1["embedding"])}
      end
    else
      {:error, :invalid_embedding_response}
    end
  end

  defp validate_vectors(_data, _count, _requested), do: {:error, :invalid_embedding_response}

  defp valid_vector_row?(%{"index" => index, "embedding" => vector}, size)
       when is_integer(index) and is_list(vector) and length(vector) == size,
       do: Enum.all?(vector, &(is_number(&1) and abs(&1) <= @max_float32))

  defp valid_vector_row?(_row, _size), do: false

  defp settings_model do
    if Code.ensure_loaded?(Backplane.Settings) do
      Backplane.Settings.get("memory.embed_model")
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp normalize_model(model) when is_binary(model) do
    model = String.trim(model)
    if model == "", do: nil, else: model
  end

  defp normalize_model(_), do: nil

  defp prepare_inputs(texts, :document), do: texts
  defp prepare_inputs(texts, :query), do: Enum.map(texts, &(@query_instruction <> &1))
end
