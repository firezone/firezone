defmodule PortalAPI.Schemas.Release do
  defmodule Response do
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "ReleaseResponse",
      description: "Latest released version of each Firezone component",
      type: :object,
      properties: %{
        apple: %Schema{type: :string, example: "1.5.10", description: "macOS and iOS Client"},
        android: %Schema{type: :string, example: "1.5.7", description: "Android Client"},
        gui: %Schema{type: :string, example: "1.5.8", description: "Windows and Linux GUI Client"},
        headless: %Schema{type: :string, example: "1.5.4", description: "Headless Client"},
        gateway: %Schema{type: :string, example: "1.4.18", description: "Gateway"}
      },
      required: [:apple, :android, :gui, :headless, :gateway]
    })
  end
end
