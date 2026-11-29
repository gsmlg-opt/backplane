defmodule Backplane.LLM.Titles.Policy do
  @moduledoc "Bounded request validation and text-only session title policy."

  @fields ~w(input generation_id language max_length)
  @uuid ~r/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
  @language ~r/\A(?:(?:[a-z]{2,3}(?:-[a-z]{3}){0,3}|[a-z]{4}|[a-z]{5,8})(?:-[a-z]{4})?(?:-(?:[a-z]{2}|[0-9]{3}))?(?:-(?:[a-z0-9]{5,8}|[0-9][a-z0-9]{3}))*(?:-[0-9a-wy-z](?:-[a-z0-9]{2,8})+)*(?:-x(?:-[a-z0-9]{1,8})+)?|x(?:-[a-z0-9]{1,8})+|en-gb-oed|i-(?:ami|bnn|default|enochian|hak|klingon|lux|mingo|navajo|pwn|tao|tay|tsu)|sgn-(?:be-fr|be-nl|ch-de)|art-lojban|cel-gaulish|no-bok|no-nyn|zh-(?:guoyu|hakka|min|min-nan|xiang))\z/i

  def validate_request(params, config) when is_map(params) do
    with :ok <- fields(params),
         {:ok, input} <- input(params["input"]),
         :ok <- generation_id(params["generation_id"]),
         {:ok, language} <- language(Map.get(params, "language", "auto")),
         {:ok, max_length} <- max_length(Map.get(params, "max_length", config.max_length), config) do
      {:ok,
       %{
         input: input,
         generation_id: params["generation_id"],
         language: language,
         max_length: max_length
       }}
    end
  end

  def validate_request(_, _),
    do: {:error, error(400, "invalid_request", "Expected a JSON object")}

  def prompt(template, request) do
    template
    |> String.replace("{{language}}", request.language)
    |> String.replace("{{max_length}}", Integer.to_string(request.max_length))
  end

  def normalize_title(text, max_length) when is_binary(text) do
    if String.valid?(text) do
      text = text |> String.normalize(:nfc) |> String.trim() |> strip_quotes()

      if text == "" or Regex.match?(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, text) or
           String.contains?(text, "```") do
        {:error, error(502, "invalid_title", "The provider returned an invalid title")}
      else
        title = text |> String.slice(0, max_length) |> String.trim_trailing()
        {:ok, title}
      end
    else
      {:error, error(502, "invalid_title", "The provider returned invalid text")}
    end
  end

  def normalize_title(_, _),
    do: {:error, error(502, "invalid_title", "The provider returned a non-text title")}

  def error(status, code, message, retry_after \\ nil) do
    %{status: status, code: code, message: message, retry_after: retry_after}
  end

  defp fields(params) do
    if Enum.all?(Map.keys(params), &(&1 in @fields)),
      do: :ok,
      else: {:error, error(400, "unknown_field", "Request contains an unsupported field")}
  end

  defp input(value) when is_binary(value) do
    cond do
      not String.valid?(value) ->
        {:error, error(400, "invalid_input", "Input must be valid UTF-8 text")}

      byte_size(value) > 24 * 1024 or String.length(value) > 6_000 ->
        {:error, error(413, "input_too_large", "Input exceeds the title service limit")}

      String.trim(value) == "" ->
        {:error, error(400, "invalid_input", "Input must contain text")}

      true ->
        {:ok, value}
    end
  end

  defp input(_), do: {:error, error(400, "invalid_input", "Input must be a string")}

  defp generation_id(value) when is_binary(value) do
    if Regex.match?(@uuid, value),
      do: :ok,
      else: {:error, error(400, "invalid_generation_id", "Generation ID must be a UUID")}
  end

  defp generation_id(_),
    do: {:error, error(400, "invalid_generation_id", "Generation ID must be a UUID")}

  defp language("auto"), do: {:ok, "auto"}

  defp language(value) when is_binary(value) and byte_size(value) <= 64 do
    if String.valid?(value) and Regex.match?(@language, value) and unique_extensions?(value),
      do: {:ok, value},
      else: {:error, error(400, "invalid_language", "Language must be a language tag or auto")}
  end

  defp language(_),
    do: {:error, error(400, "invalid_language", "Language must be a language tag or auto")}

  defp unique_extensions?(value) do
    singletons =
      value
      |> String.downcase()
      |> String.split("-")
      |> Enum.take_while(&(&1 != "x"))
      |> Enum.filter(&(byte_size(&1) == 1))

    length(singletons) == MapSet.size(MapSet.new(singletons))
  end

  defp max_length(value, config)
       when is_integer(value) and value > 0 and value <= config.max_length,
       do: {:ok, value}

  defp max_length(_, _),
    do: {:error, error(400, "invalid_max_length", "Title length exceeds the configured limit")}

  defp strip_quotes(text) do
    Enum.find_value([{"\"", "\""}, {"'", "'"}, {"“", "”"}, {"‘", "’"}, {"「", "」"}], text, fn
      {opening, closing} ->
        if String.length(text) >= 2 and String.starts_with?(text, opening) and
             String.ends_with?(text, closing) do
          text |> String.slice(1, String.length(text) - 2) |> String.trim()
        end
    end)
  end
end
