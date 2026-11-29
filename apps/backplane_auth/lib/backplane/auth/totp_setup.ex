defmodule Backplane.Auth.TOTPSetup do
  @moduledoc "Builds local authenticator setup QR images for Backplane account enrollment."

  def qr_data_uri(email, secret) do
    label = "Backplane:" <> URI.encode(email, &URI.char_unreserved?/1)
    label = if byte_size(label) <= 1024, do: label, else: "Backplane:Account"
    query = URI.encode_query(%{secret: secret, issuer: "Backplane"})

    png =
      ("otpauth://totp/" <> label <> "?" <> query)
      |> EQRCode.encode()
      |> add_quiet_zone()
      |> EQRCode.png(width: 220)

    "data:image/png;base64," <> Base.encode64(png)
  end

  defp add_quiet_zone(%EQRCode.Matrix{matrix: matrix} = qr) do
    # EQRCode renders exactly the supplied modules. Include the four-module quiet zone.
    border = List.duplicate(0, 4)
    empty_row = Tuple.duplicate(0, tuple_size(matrix) + 8)
    empty_rows = List.duplicate(empty_row, 4)

    expanded_rows =
      Enum.map(Tuple.to_list(matrix), fn row ->
        List.to_tuple(border ++ Tuple.to_list(row) ++ border)
      end)

    %{qr | matrix: List.to_tuple(empty_rows ++ expanded_rows ++ empty_rows)}
  end
end
