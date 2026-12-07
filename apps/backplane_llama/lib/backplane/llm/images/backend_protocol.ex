defmodule Backplane.LLM.Images.BackendProtocol do
  @moduledoc false

  @standard_sizes [nil, "auto", "1024x1024", "1536x1024", "1024x1536"]
  @quality [nil, "auto", "low", "medium", "high"]
  @mime_types %{"png" => "image/png", "jpeg" => "image/jpeg", "webp" => "image/webp"}
  @usage_keys ~w(input_tokens output_tokens total_tokens input_tokens_details output_tokens_details image_tokens text_tokens cached_tokens reasoning_tokens)
  @option_keys ~w(size quality output_format background)

  def validate(backend, model, action, args) do
    with :ok <- compatible_model(backend, model, action, args),
         true <- size?(model, args["size"]),
         true <- quality?(backend, model, args["quality"]),
         true <- args["background"] in [nil, "auto", "transparent", "opaque"],
         true <- format?(backend, args["output_format"]),
         false <- args["output_format"] == "jpeg" and args["background"] == "transparent",
         false <- backend == "codex" and is_binary(args["mask_asset_id"]) do
      :ok
    else
      _ -> {:error, :capability_unsupported}
    end
  end

  # For operator-supplied model IDs, a configured Images service enables its base
  # operation. Additional options require a model with a known Images contract.
  defp compatible_model(_backend, "gpt-image-" <> _model, _action, _args), do: :ok

  defp compatible_model(_backend, _model, _action, args) do
    if Enum.any?(@option_keys ++ ["mask_asset_id"], &is_binary(args[&1])) or
         args["reference_images"] not in [nil, []],
       do: {:error, :capability_unsupported},
       else: :ok
  end

  defp size?(_model, size) when size in @standard_sizes, do: true

  defp size?("gpt-image-2" <> _suffix, size) when is_binary(size) do
    case Regex.run(~r/\A([1-9]\d{0,3})x([1-9]\d{0,3})\z/, size, capture: :all_but_first) do
      [w, h] ->
        w = String.to_integer(w)
        h = String.to_integer(h)

        rem(w, 16) == 0 and rem(h, 16) == 0 and max(w, h) <= 3840 and
          max(w, h) <= 3 * min(w, h) and (w * h) in 655_360..8_294_400

      _ ->
        false
    end
  end

  defp size?(_model, _size), do: false

  defp quality?(_backend, _model, quality) when quality in @quality, do: true

  defp quality?("platform", "gpt-image-2.5-" <> _suffix, quality),
    do: quality in ["xhigh", "max"]

  defp quality?(_backend, _model, _quality), do: false

  # In the pinned Codex schema, a static image uses the default PNG representation.
  defp format?("codex", format), do: format in [nil, "png"]
  defp format?("platform", format), do: is_nil(format) or is_map_key(@mime_types, format)

  def body(route, model, args, inputs) do
    refs = inputs.references
    images = List.wrap(inputs.target) ++ Enum.map(refs, & &1.media)

    with :ok <- validate_mask(inputs.mask, inputs.target),
         :ok <- estimate_size(images ++ List.wrap(inputs.mask), route.service.max_request_bytes) do
      params =
        args
        |> Map.take(@option_keys)
        |> Map.merge(%{"model" => model, "prompt" => prompt(args["prompt"], refs, inputs.target)})
        |> backend_fields(route.backend)
        |> add_images(images, inputs.mask)

      body = Formata.JSON.encode!(params)

      if byte_size(body) <= route.service.max_request_bytes do
        path = if images == [], do: "images/generations", else: "images/edits"
        {:ok, path, body}
      else
        {:error, :payload_too_large}
      end
    end
  end

  defp backend_fields(params, "platform"), do: Map.put(params, "n", 1)
  defp backend_fields(params, "codex"), do: Map.delete(params, "output_format")

  defp prompt(prompt, [], _target), do: prompt

  defp prompt(prompt, refs, target) do
    roles = if target, do: ["edit target"], else: []

    legend =
      (roles ++ Enum.map(refs, &"#{&1.role} reference"))
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {role, i} -> "Image #{i}: #{role}" end)

    prompt <> "\n\nInput images in order:\n" <> legend
  end

  defp validate_mask(nil, _target), do: :ok

  defp validate_mask(
         %{
           width: w,
           height: h,
           has_alpha: true,
           has_transparency: true,
           mime_type: "image/png",
           bytes: bytes
         },
         %{width: w, height: h}
       )
       when is_integer(w) and is_integer(h) and byte_size(bytes) < 4 * 1024 * 1024,
       do: :ok

  defp validate_mask(_mask, _target), do: {:error, :invalid_image}

  defp estimate_size(media, limit) do
    size = Enum.sum_by(media, fn m -> 4 * div(byte_size(m.bytes) + 2, 3) end)
    if size <= limit, do: :ok, else: {:error, :payload_too_large}
  end

  defp add_images(params, [], nil), do: params

  defp add_images(params, images, mask) do
    params = Map.put(params, "images", Enum.map(images, &image_object/1))
    if mask, do: Map.put(params, "mask", image_object(mask)), else: params
  end

  defp image_object(media) do
    %{"image_url" => "data:" <> media.mime_type <> ";base64," <> Base.encode64(media.bytes)}
  end

  def result(%{status: status, headers: headers, body: body}, limit, requested_format) do
    id = request_id(headers)

    case status do
      code when code in 200..299 -> parse_result(body, id, limit, requested_format)
      code when code in [401, 403] -> {:error, :upstream_unauthorized, :response_received, id}
      429 -> {:error, :rate_limited, :response_received, id}
      code when code in 400..499 -> {:error, :upstream_rejected, :response_received, id}
      _ -> {:error, :upstream_error, :response_received, id}
    end
  end

  defp parse_result(body, id, limit, requested_format) do
    case Formata.JSON.decode(body) do
      {:ok, %{} = payload} -> parse_image(payload, id, limit, requested_format)
      _ -> {:error, :invalid_image, :response_received, id}
    end
  end

  defp parse_image(payload, id, limit, requested_format) do
    usage = usage(payload["usage"])

    with %{"data" => [%{"b64_json" => encoded} = item]} <- payload,
         true <- is_binary(encoded),
         :ok <- within_limit(byte_size(encoded), 4 * div(limit + 2, 3)),
         :ok <- check_format(payload["output_format"], requested_format),
         {:ok, bytes} when byte_size(bytes) > 0 <- Base.decode64(encoded),
         :ok <- within_limit(byte_size(bytes), limit) do
      {:ok,
       %{
         bytes: bytes,
         declared_mime: @mime_types[payload["output_format"]],
         expected_mime: @mime_types[requested_format],
         usage: usage,
         request_id: id,
         generation_id: safe_id(item["generation_id"]),
         image_metadata: metadata(item["image_metadata"])
       }}
    else
      {:error, :payload_too_large} -> image_error(:payload_too_large, id, usage)
      _ -> image_error(:invalid_image, id, usage)
    end
  end

  defp image_error(code, id, nil), do: {:error, code, :response_received, id}
  defp image_error(code, id, usage), do: {:error, code, :response_received, id, usage}

  defp within_limit(size, limit) when size <= limit, do: :ok
  defp within_limit(_, _), do: {:error, :payload_too_large}

  defp check_format(nil, _request), do: :ok

  defp check_format(format, request)
       when is_map_key(@mime_types, format) and request in [nil, format], do: :ok

  defp check_format(_format, _request), do: {:error, :invalid_image}

  defp request_id(headers) do
    Enum.find_value(
      ["x-codex-imagegen-request-id", "x-request-id", "openai-request-id"],
      fn key ->
        headers |> Map.get(key, []) |> List.first() |> safe_id()
      end
    )
  end

  defp safe_id(value) when is_binary(value) and byte_size(value) in 1..128 do
    if Regex.match?(~r/\A[a-zA-Z0-9_.:-]+\z/, value), do: value
  end

  defp safe_id(_), do: nil

  defp usage(value) when is_map(value) do
    result =
      for {key, v} <- Map.take(value, @usage_keys), reduce: %{} do
        acc when is_integer(v) and v >= 0 ->
          Map.put(acc, key, v)

        acc when is_map(v) and key in ["input_tokens_details", "output_tokens_details"] ->
          details =
            Map.filter(Map.take(v, @usage_keys), fn {_k, n} -> is_integer(n) and n >= 0 end)

          if details == %{}, do: acc, else: Map.put(acc, key, details)

        acc ->
          acc
      end

    if map_size(result) > 0, do: result
  end

  defp usage(_), do: nil

  defp metadata(%{} = value) do
    Map.filter(Map.take(value, ["width", "height"]), fn {_k, n} -> is_integer(n) and n > 0 end)
  end

  defp metadata(_), do: %{}
end
