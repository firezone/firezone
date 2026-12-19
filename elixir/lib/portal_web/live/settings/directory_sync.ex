defmodule PortalWeb.Settings.DirectorySync do
  use PortalWeb, :live_view

  alias Portal.{
    Crypto.JWK,
    Entra,
    Google,
    Okta,
    PubSub
  }

  alias PortalWeb.Settings.Components, as: SettingsComponents
  alias __MODULE__.Database

  import Ecto.Changeset

  require Logger

  @modules %{
    "entra" => Entra.Directory,
    "google" => Google.Directory,
    "okta" => Okta.Directory
  }

  @types Map.keys(@modules)

  @select_type_classes [
    "flex items-center w-full p-4 rounded border transition-colors cursor-pointer",
    "border-border bg-surface",
    "hover:bg-raised hover:border-border-emphasis"
  ]

  @common_fields ~w[name is_disabled disabled_reason is_verified error_message]a

  @fields %{
    Entra.Directory => @common_fields ++ ~w[tenant_id sync_all_groups email_field]a,
    Google.Directory =>
      @common_fields ++
        ~w[domain impersonation_email group_sync_mode orgunit_sync_enabled sync_all_domains]a,
    Okta.Directory => @common_fields ++ ~w[okta_domain client_id private_key_jwk key_id kid]a
  }

  # Fields set programmatically (not via HTML form inputs) that must be
  # preserved across validate events so they aren't lost on each keystroke.
  @programmatic_fields ~w[is_verified private_key_jwk key_id kid tenant_id domain]a

  def mount(_params, _session, socket) do
    socket =
      assign(socket,
        page_title: "Directory Sync"
      )

    if connected?(socket) do
      :ok = PubSub.Changes.subscribe(socket.assigns.subject.account.id, :directories)
    end

    {:ok,
     socket
     |> init_if_connected()
     |> Reauthentication.require_recent_sign_in(
       live_actions: [:select_type, :new, :edit],
       events: &changes_directory?/3
     )
     |> PortalWeb.Live.Helpers.drop_stale_events(&stale_event?/2)}
  end

  defp changes_directory?("request_confirm", %{"action" => action}, _socket),
    do: action in ["toggle", "delete"]

  defp changes_directory?(event, _params, _socket),
    do: event in ~w[submit_directory delete_directory toggle_directory reverify_webhook]

  defp refresh_hook_directory(%{assigns: %{live_action: :hook, directory: directory}} = socket) do
    case Database.reload(directory, socket.assigns.subject) do
      nil -> push_patch(socket, to: ~p"/#{socket.assigns.account}/settings/directory_sync")
      directory -> assign(socket, directory: directory)
    end
  end

  defp refresh_hook_directory(socket), do: socket

  # The static render shows a skeleton instead, so the directories are only
  # queried once, by the connected mount.
  defp init_if_connected(socket) do
    if connected?(socket),
      do: init(socket, new: true),
      else:
        assign(socket,
          directories: nil,
          verification_error: nil,
          open_directory_actions_id: nil,
          pending_confirm: nil
        )
  end

  defp init(socket, opts \\ []) do
    new = Keyword.get(opts, :new, false)
    directories = Database.list_all_directories(socket.assigns.subject)

    if new do
      socket
      |> assign_new(:directories, fn -> directories end)
      |> assign_new(:verification_error, fn -> nil end)
      |> assign_new(:open_directory_actions_id, fn -> nil end)
      |> assign_new(:pending_confirm, fn -> nil end)
    else
      assign(socket,
        directories: directories,
        verification_error: nil,
        open_directory_actions_id: nil,
        pending_confirm: nil
      )
    end
  end

  # New Directory
  def handle_params(%{"type" => type}, _url, %{assigns: %{live_action: :new}} = socket)
      when type in @types do
    schema = Map.get(@modules, type)
    struct = struct(schema)
    attrs = %{}
    changeset = changeset(struct, attrs)

    {:noreply,
     socket
     |> clear_verification_state()
     |> assign(
       type: type,
       verification_error: nil,
       verifying: false,
       form: to_form(changeset),
       directory_id: Ecto.UUID.generate(),
       public_jwk: nil,
       open_directory_actions_id: nil,
       pending_confirm: nil
     )}
  end

  # Edit Directory
  def handle_params(
        %{"type" => type, "id" => id},
        _url,
        %{assigns: %{live_action: :edit}} = socket
      )
      when type in @types do
    schema = Map.get(@modules, type)
    directory = Database.get_directory!(schema, id, socket.assigns.subject)
    changeset = changeset(directory, %{})

    # Extract public key if this is an Okta directory with a keypair
    public_jwk = if type == "okta", do: okta_public_jwk(directory)

    # Check if this is a legacy Google directory (has legacy_service_account_key)
    is_legacy =
      type == "google" && directory.legacy_service_account_key != nil

    {:noreply,
     socket
     |> clear_verification_state()
     |> assign(
       directory: directory,
       directory_name: directory.name,
       verifying: false,
       type: type,
       form: to_form(changeset),
       public_jwk: public_jwk,
       is_legacy: is_legacy,
       okta_setup_tab: "ui",
       open_directory_actions_id: nil,
       pending_confirm: nil
     )}
  end

  def handle_params(
        %{"type" => "okta", "id" => id},
        _url,
        %{assigns: %{live_action: :hook}} = socket
      ) do
    directory = Database.get_directory!(Okta.Directory, id, socket.assigns.subject)

    {:noreply,
     socket
     |> clear_verification_state()
     |> assign(
       directory: directory,
       type: "okta",
       okta_setup_tab: "ui",
       open_directory_actions_id: nil,
       pending_confirm: nil
     )}
  end

  def handle_params(%{"type" => _type}, _url, _socket) do
    raise PortalWeb.LiveErrors.NotFoundError
  end

  def handle_params(_params, _url, socket) do
    {:noreply, clear_verification_state(socket)}
  end

  def handle_event("close_panel", _params, socket) do
    discard_unsaved_okta_key(socket)

    {:noreply, push_patch(socket, to: ~p"/#{socket.assigns.account}/settings/directory_sync")}
  end

  def handle_event("okta_setup_tab", %{"tab" => tab}, socket)
      when tab in ["ui", "curl", "terraform"] do
    {:noreply, assign(socket, :okta_setup_tab, tab)}
  end

  def handle_event("handle_keydown", %{"key" => "Escape"}, socket)
      when socket.assigns.live_action in [:select_type, :new, :edit, :hook] do
    discard_unsaved_okta_key(socket)

    {:noreply, push_patch(socket, to: ~p"/#{socket.assigns.account}/settings/directory_sync")}
  end

  def handle_event("handle_keydown", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("validate", %{"directory" => attrs}, socket) do
    changeset = socket.assigns.form.source
    attrs = preserve_programmatic_fields(changeset, attrs)

    # EDIT: .data (original directory) so changes are relative to DB values (UPDATE semantics).
    # NEW: apply_changes() to capture all current values (INSERT semantics).
    base =
      if socket.assigns.live_action == :edit do
        changeset.data
      else
        apply_changes(changeset)
      end

    changeset =
      base
      |> changeset(attrs)
      |> clear_verification_if_trigger_fields_changed()
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, form: to_form(changeset))}
  end

  def handle_event("generate_keypair", _params, socket) do
    case new_okta_keypair(socket) do
      {:ok, attrs, public_jwk} ->
        changeset =
          socket.assigns.form.source
          |> apply_changes()
          |> changeset(attrs)
          |> put_change(:is_verified, false)

        {:noreply,
         assign(socket,
           form: to_form(changeset),
           public_jwk: public_jwk,
           verification_error: nil
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to generate a keypair. Please try again.")}
    end
  end

  def handle_event("start_verification", _params, %{assigns: %{type: "entra"}} = socket) do
    start_verification(socket)
  end

  def handle_event("start_verification", _params, socket) do
    send(self(), :do_verification)
    {:noreply, assign(socket, verifying: true)}
  end

  def handle_event("reset_verification", _params, socket) do
    # For EDIT: Use .data (original directory) so changes are tracked relative to DB values.
    # For NEW: Use apply_changes to preserve programmatically set fields (like Okta's keypair).
    changeset = socket.assigns.form.source

    base =
      if socket.assigns.live_action == :edit do
        changeset.data
      else
        apply_changes(changeset)
      end

    # Start with current changes, drop verification fields, add verification resets.
    # This preserves programmatic fields (like Okta's keypair) and form field changes.
    attrs =
      changeset.changes
      |> Map.drop([:is_verified, :domain, :tenant_id, :okta_domain])
      |> Map.put(:is_verified, false)
      |> Map.put(:domain, nil)
      |> Map.put(:tenant_id, nil)
      |> Map.put(:okta_domain, nil)
      |> Map.new(fn {k, v} -> {to_string(k), v} end)

    changeset = changeset(base, attrs)

    {:noreply,
     socket
     |> clear_verification_state()
     |> assign(verification_error: nil, form: to_form(changeset))}
  end

  def handle_event("submit_directory", _params, socket) do
    submit_directory(socket)
  end

  def handle_event("delete_directory", %{"id" => id}, socket) do
    directory = socket.assigns.directories |> Enum.find(fn d -> d.id == id end)
    socket = assign(socket, pending_confirm: nil)

    case directory && Database.delete_directory(directory, socket.assigns.subject) do
      nil ->
        {:noreply, socket}

      {:ok, _directory} ->
        unsubscribe_webhooks(directory)
        delete_okta_key(directory)

        {:noreply,
         socket
         |> init()
         |> put_flash(:success, "Directory deleted successfully.")
         |> push_patch(to: ~p"/#{socket.assigns.account}/settings/directory_sync")}

      {:error, reason} ->
        Logger.info("Failed to delete directory: #{inspect(reason)}")
        {:noreply, put_flash(socket, :error, "Failed to delete directory.")}
    end
  end

  def handle_event("toggle_directory", %{"id" => id}, socket) do
    socket = assign(socket, pending_confirm: nil)

    case Enum.find(socket.assigns.directories, &(&1.id == id)) do
      nil -> {:noreply, socket}
      directory -> toggle_directory(directory, socket)
    end
  end

  def handle_event("sync_directory", %{"id" => id}, socket) do
    directory = socket.assigns.directories |> Enum.find(fn d -> d.id == id end)

    if is_nil(directory) do
      {:noreply, put_flash(socket, :error, "Failed to queue directory sync.")}
    else
      args = %{"account_id" => directory.account_id, "directory_id" => directory.id}

      case Oban.insert(sync_module(directory).new(args)) do
        {:ok, _job} ->
          socket =
            socket
            |> init()
            |> put_flash(:success, "Directory sync has been queued successfully.")

          {:noreply, socket}

        {:error, reason} ->
          Logger.info("Failed to enqueue directory sync job",
            id: directory.id,
            reason: inspect(reason)
          )

          {:noreply, put_flash(socket, :error, "Failed to queue directory sync.")}
      end
    end
  end

  def handle_event("reverify_webhook", %{"id" => id}, socket) do
    directory = Database.get_directory!(Okta.Directory, id, socket.assigns.subject)

    {:ok, _directory} =
      directory
      |> change(webhook_verified_at: nil)
      |> Database.update_directory(socket.assigns.subject)

    {:noreply,
     push_patch(socket,
       to: ~p"/#{socket.assigns.account}/settings/directory_sync/okta/#{id}/hook"
     )}
  end

  def handle_event("toggle_directory_actions", %{"id" => id}, socket) do
    current = socket.assigns.open_directory_actions_id
    next = if current == id, do: nil, else: id

    {:noreply, assign(socket, open_directory_actions_id: next)}
  end

  def handle_event("close_directory_actions", _params, socket) do
    {:noreply, assign(socket, open_directory_actions_id: nil)}
  end

  def handle_event("request_confirm", %{"id" => id, "action" => "delete"}, socket) do
    case Enum.find(socket.assigns.directories, &(&1.id == id)) do
      nil ->
        {:noreply, assign(socket, open_directory_actions_id: nil)}

      directory ->
        stats = Database.count_deletion_stats(directory, socket.assigns.subject)

        {:noreply,
         assign(socket,
           pending_confirm: %{id: id, action: "delete", stats: stats},
           open_directory_actions_id: nil
         )}
    end
  end

  def handle_event("request_confirm", %{"id" => id, "action" => "toggle"}, socket) do
    {:noreply,
     assign(socket, pending_confirm: %{id: id, action: "toggle"}, open_directory_actions_id: nil)}
  end

  def handle_event("cancel_confirm", _params, socket) do
    {:noreply, assign(socket, pending_confirm: nil)}
  end

  defp toggle_directory_changeset(directory, true) do
    changeset(directory, %{
      "is_disabled" => true,
      "disabled_reason" => "Disabled by admin"
    })
  end

  defp toggle_directory_changeset(directory, false) do
    if directory.is_verified do
      changeset(directory, %{
        "is_disabled" => false,
        "disabled_reason" => nil,
        "error_email_count" => 0,
        "error_message" => nil,
        "errored_at" => nil
      })
    else
      changeset(directory, %{})
      |> Ecto.Changeset.add_error(
        :is_verified,
        "Directory must be verified before enabling"
      )
    end
  end

  def handle_info(:do_verification, socket) do
    start_verification(socket)
  end

  # Used after Entra admin consent to build the PKCE request without consuming
  # the verifier before the authorization-code callback.
  def handle_info({:peek_pending_verification, from}, socket) do
    send(from, {:pending_verification, socket.assigns[:pending_verification]})
    {:noreply, socket}
  end

  # Sent by OIDCController to consume and activate the Entra verification session.
  def handle_info({:get_pending_verification, from}, socket) do
    pending_verification = socket.assigns[:pending_verification]
    send(from, {:pending_verification, pending_verification})

    socket =
      case pending_verification do
        nil ->
          assign(socket, pending_verification: nil)

        pending_verification ->
          assign(socket, pending_verification: nil, active_verification: pending_verification)
      end

    {:noreply, socket}
  end

  # Entra callbacks include their verification reference so a stale callback
  # cannot consume a newer pending verifier.
  def handle_info({:get_pending_verification, verification_ref, from}, socket) do
    case socket.assigns[:pending_verification] do
      %{verification_ref: ^verification_ref} = pending_verification ->
        send(from, {:pending_verification, pending_verification})

        {:noreply,
         assign(socket,
           pending_verification: nil,
           active_verification: pending_verification
         )}

      _pending_verification ->
        send(from, {:pending_verification, nil})
        {:noreply, socket}
    end
  end

  # Sent directly by the Entra directory_sync verification controller
  def handle_info({:entra_directory_sync_complete, tenant_id, verification_ref, ack_to}, socket) do
    if active_verification?(socket, verification_ref) do
      # For EDIT: Use .data (original directory) so changes are tracked relative to DB values.
      # For NEW: Entra has no programmatically set fields, so .data works here too.
      changeset = socket.assigns.form.source

      attrs =
        changeset.changes
        |> Map.put(:is_verified, true)
        |> Map.put(:tenant_id, tenant_id)

      changeset = changeset(changeset.data, attrs)
      maybe_send_verification_ack(ack_to)

      {:noreply,
       assign(socket,
         active_verification: nil,
         form: to_form(changeset),
         verification_error: nil
       )}
    else
      maybe_send_verification_ack(ack_to)
      {:noreply, socket}
    end
  end

  def handle_info({:entra_directory_sync_complete, tenant_id, ack_to}, socket) do
    handle_info({:entra_directory_sync_complete, tenant_id, nil, ack_to}, socket)
  end

  def handle_info({:entra_directory_sync_complete, tenant_id}, socket) do
    handle_info({:entra_directory_sync_complete, tenant_id, nil, nil}, socket)
  end

  # Sent by the verification controller after the interactive administrator's
  # Workspace customer ID matches the service-account impersonation customer ID.
  def handle_info(
        {:google_directory_sync_complete, domain, verification_ref, ack_to},
        socket
      ) do
    if active_google_verification?(socket, verification_ref) do
      changeset = socket.assigns.form.source

      attrs =
        changeset.changes
        |> Map.put(:domain, domain)
        |> Map.put(:is_verified, true)
        |> Map.new(fn {key, value} -> {to_string(key), value} end)

      changeset =
        changeset
        |> apply_changes()
        |> changeset(attrs)

      maybe_send_verification_ack(ack_to)

      {:noreply,
       assign(socket,
         active_verification: nil,
         form: to_form(changeset),
         verification_error: nil,
         verifying: false
       )}
    else
      maybe_send_verification_ack(ack_to)
      {:noreply, socket}
    end
  end

  def handle_info(
        {:google_directory_sync_complete, domain, verification_ref},
        socket
      ) do
    handle_info(
      {:google_directory_sync_complete, domain, verification_ref, nil},
      socket
    )
  end

  # Sent directly by the verification controller on any failure
  def handle_info({:verification_failed, reason, verification_ref}, socket) do
    if active_verification?(socket, verification_ref) do
      {:noreply,
       assign(socket,
         active_verification: nil,
         verification_error: format_verification_error_reason(reason),
         verifying: false
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:verification_failed, reason}, socket) do
    {:noreply, assign(socket, verification_error: format_verification_error_reason(reason))}
  end

  def handle_info(:directories_changed, socket) do
    {:noreply, socket |> init() |> refresh_hook_directory()}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp maybe_send_verification_ack({pid, ref}) when is_pid(pid) do
    send(pid, {:verification_ack, ref})
    :ok
  end

  defp maybe_send_verification_ack(_), do: :ok

  defp active_verification?(socket, verification_ref) do
    case socket.assigns[:active_verification] do
      %{verification_ref: ^verification_ref} when is_binary(verification_ref) ->
        true

      _ ->
        false
    end
  end

  defp active_google_verification?(socket, verification_ref) do
    current_impersonation_email =
      socket.assigns.form.source
      |> get_field(:impersonation_email)

    case socket.assigns[:active_verification] do
      %{
        type: "google_directory_sync",
        verification_ref: ^verification_ref,
        impersonation_email: ^current_impersonation_email
      }
      when is_binary(verification_ref) ->
        true

      _ ->
        false
    end
  end

  defp clear_verification_state(socket) do
    assign(socket, active_verification: nil, pending_verification: nil)
  end

  defp format_verification_error_reason(reason) when is_binary(reason), do: reason
  defp format_verification_error_reason(reason), do: inspect(reason)

  defp verification_start_error_message({status, _body}) when is_integer(status) do
    "Failed to fetch discovery document (HTTP #{status}). Please verify your provider configuration."
  end

  defp verification_start_error_message(%Req.TransportError{reason: reason}) do
    "Unable to fetch discovery document: #{inspect(reason)}."
  end

  defp verification_start_error_message(reason) when is_binary(reason), do: reason
  defp verification_start_error_message(_reason), do: "Failed to start verification."

  def render(assigns) do
    ~H"""
    <div class="flex flex-col h-full">
      <Navigation.settings_nav
        account={@account}
        current_path={@current_path}
      />

      <%= if Portal.Account.idp_sync_enabled?(@account) do %>
        <div class="flex-1 flex flex-col overflow-hidden">
          <div class="flex items-center justify-between px-6 py-3 border-b border-border shrink-0">
            <div class="flex items-center gap-2">
              <h2 class="text-xs font-semibold text-heading">Directories</h2>
              <span :if={@directories} class="text-xs text-subtle tabular-nums">
                {length(@directories)}
              </span>
            </div>
            <div class="flex items-center gap-2">
              <Navigation.docs_action show_label path="/directory-sync" />
              <Navigation.link
                patch={~p"/#{@account}/settings/directory_sync/new"}
                class="flex items-center gap-1 px-2.5 py-1 rounded text-xs border border-border-strong text-body hover:text-heading hover:border-border-emphasis bg-surface transition-colors"
              >
                <Core.icon name="ri-add-line" class="w-3 h-3" /> Add
              </Navigation.link>
            </div>
          </div>

          <div class="flex-1 overflow-auto">
            <%= cond do %>
              <% is_nil(@directories) -> %>
                <SettingsComponents.skeleton id="directories-skeleton" />
              <% Enum.empty?(@directories) -> %>
                <div class="flex items-center justify-center h-full">
                  <div class="flex flex-col items-center gap-3 py-16">
                    <div class="w-9 h-9 rounded-lg border border-border bg-raised flex items-center justify-center">
                      <Core.icon name="ri-loop-left-line" class="w-5 h-5 text-subtle" />
                    </div>
                    <div class="text-center">
                      <p class="text-sm font-medium text-heading">No directories yet</p>
                      <p class="text-xs text-subtle mt-0.5">
                        Connect a directory to sync actors and groups automatically.
                      </p>
                    </div>
                    <Navigation.link
                      patch={~p"/#{@account}/settings/directory_sync/new"}
                      class="flex items-center gap-1 px-2.5 py-1 rounded text-xs border border-border-strong text-body hover:text-heading hover:border-border-emphasis bg-surface transition-colors"
                    >
                      <Core.icon name="ri-add-line" class="w-3 h-3" /> Add a directory
                    </Navigation.link>
                  </div>
                </div>
              <% true -> %>
                <table class="w-full text-sm border-collapse">
                  <thead class="sticky top-0 z-10 bg-raised">
                    <tr class="border-b border-border-strong">
                      <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-72">
                        Directory
                      </th>
                      <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-28">
                        Status
                      </th>
                      <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-48">
                        Tenant
                      </th>
                      <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-24">
                        Identities
                      </th>
                      <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-24">
                        Groups
                      </th>
                      <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-32">
                        Last Full Sync
                      </th>
                      <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-32">
                        Last Update
                      </th>
                      <th class="px-6 py-2.5 w-14"></th>
                    </tr>
                  </thead>
                  <tbody>
                    <.directory_row
                      :for={directory <- @directories}
                      type={directory_type(directory)}
                      account={@account}
                      directory={directory}
                      most_recent_job={directory.most_recent_job}
                      open_directory_actions_id={@open_directory_actions_id}
                      pending_confirm={@pending_confirm}
                    />
                  </tbody>
                </table>
            <% end %>
          </div>
        </div>

        <!-- Add Directory Panel -->
        <div
          id="add-directory-panel"
          class={[
            "fixed top-0 right-0 bottom-0 z-20 flex flex-col w-full lg:w-3/4 xl:w-1/2",
            "bg-elevated border-l border-border-strong",
            "shadow-[-4px_0px_20px_rgba(0,0,0,0.07)]",
            "transition-transform duration-200 ease-in-out",
            (@live_action in [:select_type, :new] && "translate-x-0") || "translate-x-full"
          ]}
          phx-window-keydown="handle_keydown"
          phx-key="Escape"
        >
          <!-- Select Directory Type -->
          <div :if={@live_action == :select_type} class="flex flex-col h-full overflow-hidden">
            <div class="shrink-0 flex items-center justify-between px-5 py-4 border-b border-border">
              <h2 class="text-sm font-semibold text-heading">Select Directory Type</h2>
              <Form.icon_button icon="ri-close-line" title="Close (Esc)" phx-click="close_panel" />
            </div>
            <div class="flex-1 overflow-y-auto px-5 py-4">
              <p class="mb-4 text-xs text-subtle">
                Select a directory type to add:
              </p>
              <ul class="flex flex-col gap-2">
                <li>
                  <Navigation.link
                    patch={~p"/#{@account}/settings/directory_sync/google/new"}
                    class={select_type_classes()}
                  >
                    <span class="flex items-center gap-3 w-2/5 shrink-0">
                      <Core.provider_icon provider="google" size="xl" />
                      <span class="text-sm font-medium text-heading">Google</span>
                    </span>
                    <span class="text-xs text-body">
                      Sync users and groups from Google Workspace.
                    </span>
                  </Navigation.link>
                </li>
                <li>
                  <Navigation.link
                    patch={~p"/#{@account}/settings/directory_sync/entra/new"}
                    class={select_type_classes()}
                  >
                    <span class="flex items-center gap-3 w-2/5 shrink-0">
                      <Core.provider_icon provider="entra" size="xl" />
                      <span class="text-sm font-medium text-heading">Entra</span>
                    </span>
                    <span class="text-xs text-body">
                      Sync users and groups from Microsoft Entra ID.
                    </span>
                  </Navigation.link>
                </li>
                <li>
                  <Navigation.link
                    patch={~p"/#{@account}/settings/directory_sync/okta/new"}
                    class={select_type_classes()}
                  >
                    <span class="flex items-center gap-3 w-2/5 shrink-0">
                      <Core.provider_icon provider="okta" size="xl" />
                      <span class="text-sm font-medium text-heading">Okta</span>
                    </span>
                    <span class="text-xs text-body">
                      Sync users and groups from Okta.
                    </span>
                  </Navigation.link>
                </li>
              </ul>
            </div>
          </div>

          <!-- New Directory Form -->
          <div
            :if={@live_action == :new and assigns[:form] != nil}
            class="flex flex-col h-full overflow-hidden"
          >
            <div class="shrink-0 flex items-center justify-between px-5 py-4 border-b border-border">
              <div class="flex items-center gap-2">
                <Navigation.link
                  patch={~p"/#{@account}/settings/directory_sync/new"}
                  class="flex items-center justify-center w-6 h-6 rounded text-subtle hover:text-heading hover:bg-raised transition-colors"
                  title="Back"
                >
                  <Core.icon name="ri-arrow-left-line" class="w-4 h-4" />
                </Navigation.link>
                <div class="flex items-center gap-2">
                  <Core.provider_icon provider={@type} size="md" />
                  <h2 class="text-sm font-semibold text-heading">
                    Add {titleize(@type)} Directory
                  </h2>
                  <Navigation.docs_action path={"/directory-sync/#{@type}"} />
                </div>
              </div>
              <Form.icon_button icon="ri-close-line" title="Close (Esc)" phx-click="close_panel" />
            </div>
            <div class="flex-1 overflow-y-auto px-5 py-4">
              <.directory_form
                verification_error={@verification_error}
                verifying={assigns[:verifying] || false}
                form={@form}
                type={@type}
                submit_event="submit_directory"
                public_jwk={assigns[:public_jwk]}
              />
            </div>
            <Form.panel_footer>
              <Form.panel_footer_button phx-click="close_panel">
                Cancel
              </Form.panel_footer_button>
              <Form.panel_footer_button
                form="directory-form"
                type="submit"
                style="primary"
                disabled={not @form.source.valid?}
              >
                Create
              </Form.panel_footer_button>
            </Form.panel_footer>
          </div>
        </div>

        <!-- Edit Directory Panel -->
        <div
          id="edit-directory-panel"
          class={[
            "fixed top-0 right-0 bottom-0 z-20 flex flex-col w-full lg:w-3/4 xl:w-1/2",
            "bg-elevated border-l border-border-strong",
            "shadow-[-4px_0px_20px_rgba(0,0,0,0.07)]",
            "transition-transform duration-200 ease-in-out",
            (@live_action == :edit && assigns[:form] != nil && "translate-x-0") || "translate-x-full"
          ]}
          phx-window-keydown="handle_keydown"
          phx-key="Escape"
        >
          <div
            :if={@live_action == :edit and assigns[:form] != nil}
            class="flex flex-col h-full overflow-hidden"
          >
            <Form.panel_header title={"Edit #{assigns[:directory_name]}"} variant="plain">
              <:leading><Core.provider_icon provider={@type} size="md" /></:leading>
              <:adornment><Navigation.docs_action path={"/directory-sync/#{@type}"} /></:adornment>
            </Form.panel_header>
            <div class="flex-1 overflow-y-auto px-5 py-4">
              <Core.flash :if={assigns[:is_legacy]} kind={:warning_inline} class="mb-4">
                This directory uses legacy credentials and needs to be updated to use Firezone's shared service account.
                <Navigation.website_link path="/kb/">Read the docs</Navigation.website_link>
                to setup domain-wide delegation, then click <strong>Verify Now</strong>
                and <strong>Save</strong> below.
              </Core.flash>
              <.directory_form
                verification_error={@verification_error}
                verifying={assigns[:verifying] || false}
                form={@form}
                type={@type}
                submit_event="submit_directory"
                public_jwk={assigns[:public_jwk]}
                okta_setup_tab={@okta_setup_tab}
              />
            </div>
            <Form.panel_footer>
              <Form.panel_footer_button phx-click="close_panel">
                Cancel
              </Form.panel_footer_button>
              <Form.panel_footer_button
                form="directory-form"
                type="submit"
                style="primary"
                disabled={
                  not @form.source.valid? or Enum.empty?(@form.source.changes) or not verified?(@form)
                }
              >
                Save
              </Form.panel_footer_button>
            </Form.panel_footer>
          </div>
        </div>

        <div
          id="hook-directory-panel"
          class={[
            "fixed top-0 right-0 bottom-0 z-20 flex flex-col w-full lg:w-3/4 xl:w-1/2",
            "bg-elevated border-l border-border-strong",
            "shadow-[-4px_0px_20px_rgba(0,0,0,0.07)]",
            "transition-transform duration-200 ease-in-out",
            (@live_action == :hook && assigns[:directory] != nil && "translate-x-0") ||
              "translate-x-full"
          ]}
          phx-window-keydown="handle_keydown"
          phx-key="Escape"
        >
          <div
            :if={@live_action == :hook and assigns[:directory] != nil}
            class="flex flex-col h-full overflow-hidden"
          >
            <Form.panel_header title="Set up the Okta event hook" variant="plain">
              <:leading><Core.provider_icon provider="okta" size="md" /></:leading>
              <:adornment><Navigation.docs_action path="/directory-sync/okta" /></:adornment>
            </Form.panel_header>
            <div class="flex-1 overflow-y-auto px-5 py-4">
              <p class="text-sm text-body">
                Okta can send changes to Firezone as they happen. Without an event hook, changes
                arrive with the next full sync. This page updates as soon as Okta verifies the hook.
              </p>
              <div class="mt-4 p-4 border border-border bg-raised rounded">
                <.okta_event_hook_details
                  directory={@directory}
                  setup_tab={@okta_setup_tab}
                />
              </div>
            </div>
            <Form.panel_footer>
              <Form.panel_footer_button phx-click="close_panel">
                Continue without event hooks
              </Form.panel_footer_button>
              <Core.initial_connection_status
                type="the event hook"
                waiting="Waiting for Okta to verify..."
                done="Verified, click to continue"
                size="sm"
                skip_confirm="Close before Okta has verified the hook?"
                navigate={~p"/#{@account}/settings/directory_sync"}
                connected?={not is_nil(@directory.webhook_verified_at)}
              />
            </Form.panel_footer>
          </div>
        </div>
      <% else %>
        <div class="flex-1 flex flex-col overflow-hidden">
          <div class="flex items-center justify-between px-6 py-3 border-b border-border shrink-0">
            <div class="flex items-center gap-2">
              <h2 class="text-xs font-semibold text-heading">Directories</h2>
            </div>
            <div class="flex items-center gap-2">
              <Navigation.docs_action show_label path="/directory-sync" />
            </div>
          </div>

          <div class="flex-1 overflow-hidden relative">
            <div class="blur-xs pointer-events-none select-none opacity-60">
              <table class="w-full text-sm border-collapse">
                <thead class="bg-raised">
                  <tr class="border-b border-border-strong">
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-64">
                      Directory
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-28">
                      Status
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-48">
                      Tenant
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-28">
                      Identities
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-28">
                      Groups
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-40">
                      Last Full Sync
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-40">
                      Last Update
                    </th>
                    <th class="px-6 py-2.5 w-14"></th>
                  </tr>
                </thead>
                <tbody>
                  <tr class="border-b border-border">
                    <td class="px-6 py-3">
                      <div class="flex items-center gap-3">
                        <Core.provider_icon provider="google" size="lg" />
                        <div class="min-w-0">
                          <span class="text-sm font-medium text-heading">
                            Google Workspace
                          </span>
                          <span class="block text-xs text-subtle font-mono">
                            acme.com
                          </span>
                        </div>
                      </div>
                    </td>
                    <td class="px-6 py-3 w-28">
                      <span class="inline-flex items-center px-1.5 py-0.5 rounded text-xs font-medium bg-success-light text-success">
                        Active
                      </span>
                    </td>
                    <td class="px-6 py-3 w-48">
                      <span class="text-sm text-body font-mono">acme.com</span>
                    </td>
                    <td class="px-6 py-3 w-28 text-sm text-heading tabular-nums">42</td>
                    <td class="px-6 py-3 w-28 text-sm text-heading tabular-nums">8</td>
                    <td class="px-6 py-3 w-40 text-xs text-body">2 hours ago</td>
                    <td class="px-6 py-3 w-40 text-xs text-body">5 minutes ago</td>
                    <td class="px-6 py-3 w-14"></td>
                  </tr>
                  <tr class="border-b border-border">
                    <td class="px-6 py-3">
                      <div class="flex items-center gap-3">
                        <Core.provider_icon provider="entra" size="lg" />
                        <div class="min-w-0">
                          <span class="text-sm font-medium text-heading">
                            Microsoft Entra
                          </span>
                          <span class="block text-xs text-subtle font-mono">
                            contoso.onmicrosoft.com
                          </span>
                        </div>
                      </div>
                    </td>
                    <td class="px-6 py-3 w-28">
                      <span class="inline-flex items-center px-1.5 py-0.5 rounded text-xs font-medium bg-success-light text-success">
                        Active
                      </span>
                    </td>
                    <td class="px-6 py-3 w-48">
                      <span class="text-sm text-body font-mono truncate block">
                        contoso.onmicrosoft.com
                      </span>
                    </td>
                    <td class="px-6 py-3 w-28 text-sm text-heading tabular-nums">
                      128
                    </td>
                    <td class="px-6 py-3 w-28 text-sm text-heading tabular-nums">15</td>
                    <td class="px-6 py-3 w-40 text-xs text-body">1 hour ago</td>
                    <td class="px-6 py-3 w-40 text-xs text-body">5 minutes ago</td>
                    <td class="px-6 py-3 w-14"></td>
                  </tr>
                </tbody>
              </table>
            </div>

            <div class="absolute inset-0 flex items-end justify-center pb-[20%]">
              <div class="flex flex-col items-center gap-3 bg-elevated border border-border rounded-lg shadow-lg px-8 py-6 text-subtle">
                <Core.icon name="ri-loop-left-line" class="w-8 h-8" />
                <div class="flex flex-col items-center gap-1 text-center">
                  <p class="text-sm font-medium text-heading">
                    Automate User & Group Management
                  </p>
                  <p class="text-xs">
                    Connect your identity provider to automatically sync users and groups.
                  </p>
                </div>
                <Form.button
                  style="primary"
                  icon="ri-sparkling-fill"
                  navigate={~p"/#{@account}/settings/account"}
                >
                  Upgrade to Unlock
                </Form.button>
              </div>
            </div>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  attr :type, :string, required: true
  attr :directory, :any, required: true

  defp webhook_activity(%{type: "okta", directory: %{webhook_verified_at: nil}} = assigns) do
    ~H"""
    <Core.popover>
      <:target>
        <span class="inline-flex items-center gap-1 text-xs text-warning">
          <Core.icon name="ri-error-warning-line" class="w-3.5 h-3.5 shrink-0" /> Not set up
        </span>
      </:target>
      <:content>
        Okta can send user and group changes as they happen. Set up the event hook from
        the row menu.
      </:content>
    </Core.popover>
    """
  end

  defp webhook_activity(assigns) do
    ~H"""
    <Core.popover>
      <:target>
        <span class="text-xs text-body underline underline-offset-2 decoration-1 decoration-dotted">
          <Core.relative_datetime datetime={@directory.webhook_received_at} popover={false} />
        </span>
      </:target>
      <:content>
        <p>{receives(@type)}</p>
        <p :if={@directory.webhook_received_at} class="mt-1">
          Last received {@directory.webhook_received_at}.
        </p>
        <p :if={is_nil(@directory.webhook_received_at)} class="mt-1">Nothing received yet.</p>
      </:content>
    </Core.popover>
    """
  end

  attr :directory, :any, required: true

  defp okta_event_hook_status(%{directory: %{webhook_verified_at: nil}} = assigns) do
    ~H"""
    <span class="text-xs text-subtle">Not verified</span>
    """
  end

  defp okta_event_hook_status(assigns) do
    ~H"""
    <span class="flex items-center gap-1 text-xs text-success">
      <Core.icon name="ri-check-line" class="w-3.5 h-3.5" /> Verified
      <Core.relative_datetime datetime={@directory.webhook_verified_at} />
    </span>
    """
  end

  attr :directory, :any, required: true
  attr :setup_tab, :string, required: true

  defp okta_event_hook_details(assigns) do
    ~H"""
    <p class="mb-3 text-xs text-body">
      Choose a way to set up the event hook.
    </p>
    <div class="flex border-b border-border mb-3" role="tablist">
      <button
        :for={
          {tab, label, icon} <- [
            {"ui", "Okta Admin Console", "ri-window-line"},
            {"curl", "cURL", "ri-terminal-line"},
            {"terraform", "Terraform", "icon-terraform"}
          ]
        }
        type="button"
        role="tab"
        aria-selected={to_string(@setup_tab == tab)}
        phx-click="okta_setup_tab"
        phx-value-tab={tab}
        class={[
          "flex items-center gap-1.5 px-4 py-2 text-xs font-medium border-b-2 -mb-px whitespace-nowrap transition-colors",
          @setup_tab == tab && "border-brand text-brand",
          @setup_tab != tab &&
            "border-transparent text-body hover:text-heading hover:border-border-strong"
        ]}
      >
        <Core.icon name={icon} class="w-3.5 h-3.5 shrink-0" />
        {label}
      </button>
    </div>
    <ol :if={@setup_tab == "ui"} class="list-decimal list-inside space-y-3 text-xs text-body">
      <li>
        In the Okta Admin Console, go to <strong>Workflow → Event Hooks</strong>
        and click <strong>Create Event Hook</strong>.
      </li>
      <li>
        <strong>Name:</strong> enter any name, for example <code>Firezone</code>.
      </li>
      <li>
        <strong>URL:</strong>
        paste this endpoint.
        <div class="mt-1 ml-5">
          <.copy_value id="okta-hook-url" value={Okta.Webhooks.endpoint_url(@directory.id)} />
        </div>
      </li>
      <li>
        <strong>Authentication field:</strong>
        enter this header name.
        <div class="mt-1 ml-5"><.copy_value id="okta-hook-header" value="Authorization" /></div>
      </li>
      <li>
        <strong>Authentication secret:</strong>
        paste this value.
        <div class="mt-1 ml-5">
          <.copy_value id="okta-hook-secret" value={@directory.webhook_secret} />
        </div>
      </li>
      <li><strong>Custom header fields:</strong> leave empty.</li>
      <li>
        <strong>Subscribe to events:</strong>
        paste each of these names into the picker and
        select the match. There are {length(Okta.Webhooks.events())} of them.
        <div class="mt-1 ml-5 space-y-1">
          <.copy_value
            :for={{type, name} <- Okta.Webhooks.events()}
            id={"okta-hook-event-#{String.replace(type, ".", "-")}"}
            value={name}
            hint={type}
          />
        </div>
      </li>
      <li>Click <strong>Save & Continue</strong>, then <strong>Verify</strong>.</li>
    </ol>
    <div :if={@setup_tab == "curl"}>
      <p class="text-xs text-body">
        Replace <code>OKTA_API_TOKEN</code>
        with an API token from <strong>Security → API → Tokens</strong>
        in Okta. Then click <strong>Verify</strong> next to the new hook in Okta.
      </p>
      <Core.code_block id="okta-hook-curl" class="mt-2 rounded text-xs">
        {okta_hook_curl(@directory)}
      </Core.code_block>
    </div>
    <div :if={@setup_tab == "terraform"}>
      <p class="text-xs text-body">
        Add these resources to a configuration that uses the official <code>okta/okta</code>
        provider. Applying it creates and verifies the event hook.
      </p>
      <Core.code_block id="okta-hook-terraform" class="mt-2 rounded text-xs">
        {okta_hook_terraform(@directory)}
      </Core.code_block>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :value, :string, required: true
  attr :hint, :string, default: nil

  defp copy_value(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="CopyClipboard"
      class="flex items-center gap-2 px-3 py-2 rounded border border-border bg-raised"
    >
      <span id={"#{@id}-text"} class="hidden">{@value}</span>
      <div class="flex-1 min-w-0">
        <code class="block text-xs font-mono text-body break-all">{@value}</code>
        <code :if={@hint} class="block text-[10px] font-mono text-subtle break-all">{@hint}</code>
      </div>
      <button
        type="button"
        data-copy-to-clipboard-target={"#{@id}-text"}
        class="shrink-0 text-subtle hover:text-heading transition-colors"
        title="Copy to clipboard"
      >
        <span id={"#{@id}-default-message"}>
          <Core.icon name="ri-clipboard-line" class="w-4 h-4" />
        </span>
        <span id={"#{@id}-success-message"} class="hidden">
          <Core.icon name="ri-check-line" class="w-4 h-4 text-success" />
        </span>
      </button>
    </div>
    """
  end

  defp okta_hook_curl(directory) do
    events =
      Okta.Webhooks.events()
      |> Enum.map_join(",\n", fn {type, _name} -> ~s(        "#{type}") end)

    """
    curl -X POST "https://#{directory.okta_domain}/api/v1/eventHooks" \\
      -H "Authorization: SSWS ${OKTA_API_TOKEN}" \\
      -H "Accept: application/json" \\
      -H "Content-Type: application/json" \\
      -d '{
        "name": "Firezone",
        "events": {
          "type": "EVENT_TYPE",
          "items": [
    #{events}
          ]
        },
        "channel": {
          "type": "HTTP",
          "version": "1.0.0",
          "config": {
            "uri": "#{Okta.Webhooks.endpoint_url(directory.id)}",
            "authScheme": {
              "type": "HEADER",
              "key": "Authorization",
              "value": "#{directory.webhook_secret}"
            }
          }
        }
      }'
    """
  end

  defp okta_hook_terraform(directory) do
    events =
      Okta.Webhooks.events()
      |> Enum.map_join("\n", fn {type, _name} -> ~s(    "#{type}",) end)

    """
    resource "okta_event_hook" "firezone" {
      name = "Firezone"
      events = [
    #{events}
      ]

      channel = {
        type    = "HTTP"
        version = "1.0.0"
        uri     = "#{Okta.Webhooks.endpoint_url(directory.id)}"
      }

      auth = {
        type  = "HEADER"
        key   = "Authorization"
        value = "#{directory.webhook_secret}"
      }
    }

    resource "okta_event_hook_verification" "firezone" {
      event_hook_id = okta_event_hook.firezone.id
    }
    """
  end

  defp receives("entra") do
    "Microsoft Entra sends user and group changes as they happen."
  end

  defp receives("google") do
    "Google sends user changes as they happen. Group changes come with the full sync."
  end

  defp receives("okta"), do: "Okta sends user and group changes as they happen."

  attr :type, :string, required: true
  attr :account, :any, required: true
  attr :directory, :any, required: true
  attr :most_recent_job, :map, default: nil
  attr :open_directory_actions_id, :string, default: nil
  attr :pending_confirm, :map, default: nil

  defp directory_row(assigns) do
    is_legacy = assigns.type == "google" && assigns.directory.legacy_service_account_key != nil
    toggle_disabled = assigns.directory.is_disabled and not assigns.account.features.idp_sync
    pending_confirm = directory_pending_confirm(assigns.directory, assigns.pending_confirm)

    assigns =
      assign(assigns,
        is_legacy: is_legacy,
        toggle_disabled: toggle_disabled,
        is_pending_toggle: match?(%{action: "toggle"}, pending_confirm),
        is_pending_delete: match?(%{action: "delete"}, pending_confirm),
        deletion_summary: deletion_summary(pending_confirm[:stats])
      )

    ~H"""
    <tr class={[
      "border-b transition-colors",
      @is_pending_toggle && "border-warning/30 bg-warning-light",
      @is_pending_delete && "border-danger/30 bg-danger-light",
      !@is_pending_toggle && !@is_pending_delete && "border-border hover:bg-raised"
    ]}>
      <td class="px-6 py-3">
        <div class="flex items-center gap-3">
          <Core.provider_icon provider={@type} size="lg" />
          <div class="min-w-0">
            <div class="flex items-center gap-2">
              <span
                class={[
                  "text-sm font-medium truncate",
                  @is_pending_toggle && "text-warning",
                  @is_pending_delete && "text-danger",
                  !@is_pending_toggle && !@is_pending_delete && "text-heading"
                ]}
                title={@directory.name}
              >
                {@directory.name}
              </span>
              <Core.badge :if={@is_legacy} type="warning">LEGACY</Core.badge>
            </div>
            <span class="text-xs text-subtle font-mono">{@directory.id}</span>
          </div>
        </div>
      </td>
      <%= cond do %>
        <% @is_pending_toggle -> %>
          <td colspan="7" class="px-6 py-3">
            <div class="flex items-center gap-4">
              <span class="text-xs text-warning">
                {if @directory.is_disabled,
                  do: "Enable this directory?",
                  else: "Disable this directory? It will no longer sync while disabled."}
              </span>
              <div class="flex items-center gap-2 ml-auto shrink-0">
                <Form.button phx-click="cancel_confirm" size="xs">
                  Cancel
                </Form.button>
                <Form.button
                  phx-click="toggle_directory"
                  phx-value-id={@directory.id}
                  size="xs"
                  style="warning"
                >
                  {if @directory.is_disabled, do: "Enable", else: "Disable"}
                </Form.button>
              </div>
            </div>
          </td>
        <% @is_pending_delete -> %>
          <td colspan="7" class="px-6 py-3">
            <div class="flex items-center gap-4">
              <div class="text-xs text-danger space-y-1">
                <p>Delete this directory? This cannot be undone.</p>
                <p
                  :if={@deletion_summary}
                  id={"directory-#{@directory.id}-deletion-stats"}
                >
                  This will permanently delete {@deletion_summary}.
                </p>
              </div>
              <div class="flex items-center gap-2 ml-auto shrink-0">
                <Form.button phx-click="cancel_confirm" size="xs">
                  Cancel
                </Form.button>
                <Form.button
                  phx-click="delete_directory"
                  phx-value-id={@directory.id}
                  size="xs"
                  style="danger"
                >
                  Delete
                </Form.button>
              </div>
            </div>
          </td>
        <% true -> %>
          <td class="px-6 py-3 w-28">
            <.directory_status_badge directory={@directory} />
          </td>
          <td class="px-6 py-3 w-48">
            <span class="text-sm text-body font-mono truncate block">
              {directory_identifier(@type, @directory) || "—"}
            </span>
          </td>
          <td class="px-6 py-3 w-28 text-sm text-heading tabular-nums">
            <Navigation.link
              navigate={~p"/#{@account}/actors?actors_filter[directory_id]=#{@directory.id}"}
              class="hover:underline"
            >
              {@directory.actors_count}
            </Navigation.link>
          </td>
          <td class="px-6 py-3 w-28 text-sm text-heading tabular-nums">
            <Navigation.link
              navigate={~p"/#{@account}/groups?groups_filter[directory_id]=#{@directory.id}"}
              class="hover:underline"
            >
              {@directory.groups_count}
            </Navigation.link>
          </td>
          <td class="px-6 py-3 w-40">
            <%= case @most_recent_job do %>
              <% %{state: "executing"} = job -> %>
                <span class="flex items-center gap-1.5 text-xs text-brand">
                  <Core.icon name="ri-loop-left-line" class="w-3.5 h-3.5 animate-spin" />
                  syncing ({format_duration(job.elapsed_seconds)})
                </span>
              <% %{state: state} when state in ["available", "scheduled"] -> %>
                <span class="flex items-center gap-1.5 text-xs text-subtle">
                  <Core.icon name="ri-time-line" class="w-3.5 h-3.5" /> queued
                </span>
              <% %{state: "completed"} = job -> %>
                <span class="text-xs text-body">
                  <Core.relative_datetime datetime={job.completed_at} />
                </span>
              <% _ -> %>
                <%= if @directory.synced_at do %>
                  <span class="text-xs text-body">
                    <Core.relative_datetime datetime={@directory.synced_at} />
                  </span>
                <% else %>
                  <span class="text-xs text-subtle">Never</span>
                <% end %>
            <% end %>
          </td>
          <td class="px-6 py-3 w-40">
            <.webhook_activity type={@type} directory={@directory} />
          </td>
          <td class="px-6 py-3 w-14">
            <div class="flex justify-end">
              <Core.actions_dropdown
                open={@open_directory_actions_id == @directory.id}
                close_event="close_directory_actions"
                phx-click="toggle_directory_actions"
                phx-value-id={@directory.id}
              >
                <Navigation.link
                  patch={~p"/#{@account}/settings/directory_sync/#{@type}/#{@directory.id}/edit"}
                  class="flex items-center gap-2.5 w-full px-3 py-2 text-xs text-left hover:bg-raised transition-colors text-body"
                >
                  <Core.icon name="ri-pencil-line" class="w-3.5 h-3.5 shrink-0" /> Edit
                </Navigation.link>
                <button
                  type="button"
                  phx-click="sync_directory"
                  phx-value-id={@directory.id}
                  disabled={@directory.is_disabled or @directory.has_active_job}
                  class="flex items-center gap-2.5 w-full px-3 py-2 text-xs text-left hover:bg-raised transition-colors text-body disabled:opacity-50 disabled:cursor-not-allowed"
                >
                  <Core.icon name="ri-loop-left-line" class="w-3.5 h-3.5 shrink-0" /> Sync Now
                </button>
                <button
                  :if={@type == "okta"}
                  type="button"
                  phx-click="reverify_webhook"
                  phx-value-id={@directory.id}
                  class="flex items-center gap-2.5 w-full px-3 py-2 text-xs text-left hover:bg-raised transition-colors text-body"
                >
                  <Core.icon name="ri-flashlight-line" class="w-3.5 h-3.5 shrink-0" />
                  {if @directory.webhook_verified_at,
                    do: "Re-verify event hook",
                    else: "Set up event hook"}
                </button>
                <div class="my-1 border-t border-border"></div>
                <Navigation.link
                  :if={@directory.is_disabled and @directory.disabled_reason == "Sync error"}
                  patch={~p"/#{@account}/settings/directory_sync/#{@type}/#{@directory.id}/edit"}
                  class="flex items-center gap-2.5 w-full px-3 py-2 text-xs text-left hover:bg-raised transition-colors text-body"
                >
                  <Core.icon name="ri-flashlight-line" class="w-3.5 h-3.5 shrink-0" />
                  Re-verify to enable
                </Navigation.link>
                <button
                  :if={not (@directory.is_disabled and @directory.disabled_reason == "Sync error")}
                  type="button"
                  phx-click="request_confirm"
                  phx-value-id={@directory.id}
                  phx-value-action="toggle"
                  class="flex items-center gap-2.5 w-full px-3 py-2 text-xs text-left hover:bg-raised transition-colors text-body"
                >
                  <Core.icon
                    name={
                      if @directory.is_disabled,
                        do: "ri-play-circle-line",
                        else: "ri-pause-circle-line"
                    }
                    class="w-3.5 h-3.5 shrink-0"
                  />
                  {if @directory.is_disabled, do: "Enable", else: "Disable"}
                </button>
                <div class="my-1 border-t border-border"></div>
                <button
                  type="button"
                  phx-click="request_confirm"
                  phx-value-id={@directory.id}
                  phx-value-action="delete"
                  class="flex items-center gap-2.5 w-full px-3 py-2 text-xs text-left hover:bg-raised transition-colors text-error"
                >
                  <Core.icon name="ri-delete-bin-line" class="w-3.5 h-3.5 shrink-0" /> Delete
                </button>
              </Core.actions_dropdown>
            </div>
          </td>
      <% end %>
    </tr>
    """
  end

  defp directory_pending_confirm(%{id: id}, %{id: id} = pending_confirm), do: pending_confirm
  defp directory_pending_confirm(_directory, _pending_confirm), do: nil

  attr :directory, :any, required: true

  defp directory_status_badge(assigns) do
    ~H"""
    <%= cond do %>
      <% @directory.is_disabled and @directory.disabled_reason == "Sync error" -> %>
        <span class="inline-flex items-center text-[10px] font-semibold px-1.5 py-0.5 rounded bg-danger-light text-danger">
          Error
        </span>
      <% @directory.is_disabled -> %>
        <span class="inline-flex items-center text-[10px] font-semibold px-1.5 py-0.5 rounded bg-raised text-subtle">
          Disabled
        </span>
      <% @directory.errored_at -> %>
        <span class="inline-flex items-center text-[10px] font-semibold px-1.5 py-0.5 rounded bg-warning-light text-warning">
          Warning
        </span>
      <% @directory.is_verified -> %>
        <span class="inline-flex items-center text-[10px] font-semibold px-1.5 py-0.5 rounded bg-success-light text-success">
          Active
        </span>
      <% true -> %>
        <span class="inline-flex items-center text-[10px] font-semibold px-1.5 py-0.5 rounded bg-raised text-subtle">
          Unverified
        </span>
    <% end %>
    """
  end

  defp format_duration(nil), do: "-"
  defp format_duration(seconds) when seconds < 60, do: "#{seconds}s"

  defp format_duration(seconds) do
    minutes = div(seconds, 60)
    remaining_seconds = rem(seconds, 60)

    if remaining_seconds > 0 do
      "#{minutes}m #{remaining_seconds}s"
    else
      "#{minutes}m"
    end
  end

  defp deletion_summary(nil), do: nil

  defp deletion_summary(stats) do
    [
      {stats.actors, ngettext("actor", "actors", stats.actors)},
      {stats.identities, ngettext("identity", "identities", stats.identities)},
      {stats.groups, ngettext("group", "groups", stats.groups)},
      {stats.policies, ngettext("policy", "policies", stats.policies)}
    ]
    |> Enum.filter(fn {count, _noun} -> count > 0 end)
    |> Enum.map(fn {count, noun} -> "#{count} #{noun}" end)
    |> case do
      [] -> nil
      [only] -> only
      parts -> Enum.join(Enum.drop(parts, -1), ", ") <> " and " <> List.last(parts)
    end
  end

  attr :form, :any, required: true
  attr :type, :string, required: true
  attr :submit_event, :string, required: true
  attr :verification_error, :any, default: nil
  attr :verifying, :boolean, default: false
  attr :public_jwk, :any, default: nil
  attr :okta_setup_tab, :string, default: "ui"

  defp directory_form(assigns) do
    ~H"""
    <.form
      id="directory-form"
      for={@form}
      phx-change="validate"
      phx-submit={@submit_event}
    >
      <div class="space-y-6">
        <div>
          <label
            for={@form[:name].id}
            class="block text-xs font-medium text-body mb-1.5"
          >
            Name <span class="text-error">*</span>
          </label>
          <Form.input
            field={@form[:name]}
            type="text"
            autocomplete="off"
            phx-debounce="300"
            data-1p-ignore
            required
          />
          <p class="mt-1 text-xs text-subtle">
            Enter a name to identify this directory.
          </p>
        </div>

        <fieldset :if={@type == "entra"}>
          <legend class="block text-xs font-medium text-body mb-3">
            Group sync mode
          </legend>
          <% sync_all_groups = get_field(@form.source, :sync_all_groups) %>
          <div class="grid gap-3 md:grid-cols-2">
            <label class={[
              "flex flex-col p-3 border rounded cursor-pointer transition-all",
              if(sync_all_groups == false,
                do: "border-brand bg-raised",
                else: "border-border hover:border-border-emphasis"
              )
            ]}>
              <input
                type="radio"
                name={@form[:sync_all_groups].name}
                value="false"
                checked={sync_all_groups == false}
                class="sr-only"
              />
              <span class="text-sm font-semibold text-heading mb-1">
                Assigned groups only
              </span>
              <span class="text-xs text-body">
                Only groups assigned to the
                <code class="text-xs"><strong>Firezone Authentication</strong></code>
                managed application will be synced. Requires Entra ID P1/P2 or higher.
                <strong class="block mt-1">Recommended for most users.</strong>
              </span>
            </label>

            <label class={[
              "flex flex-col p-3 border rounded cursor-pointer transition-all",
              if(sync_all_groups == true,
                do: "border-brand bg-raised",
                else: "border-border hover:border-border-emphasis"
              )
            ]}>
              <input
                type="radio"
                name={@form[:sync_all_groups].name}
                value="true"
                checked={sync_all_groups == true}
                class="sr-only"
              />
              <span class="text-sm font-semibold text-heading mb-1">
                All groups
              </span>
              <span class="text-xs text-body">
                All groups from your directory will be synced. Use this for Entra ID Free or to sync all groups without managing assignments.
              </span>
            </label>
          </div>
        </fieldset>

        <div :if={@type == "entra"}>
          <Form.input
            field={@form[:email_field]}
            type="select"
            label="Email Field"
            options={[
              {"User Principal Name (userPrincipalName)", "userPrincipalName"},
              {"Mail (mail)", "mail"}
            ]}
            required
          />
          <p class="mt-1 text-xs text-subtle">
            The Microsoft Graph user field to use as the primary email during directory sync.
          </p>
        </div>

        <div :if={@type == "google"}>
          <label
            for={@form[:impersonation_email].id}
            class="block text-xs font-medium text-body mb-1.5"
          >
            Impersonation Email <span class="text-error">*</span>
          </label>
          <Form.input
            field={@form[:impersonation_email]}
            type="text"
            autocomplete="off"
            phx-debounce="300"
            data-1p-ignore
            required
          />
          <p class="mt-1 text-xs text-subtle">
            Enter the admin email address to impersonate for directory sync.
          </p>
        </div>

        <fieldset :if={@type == "google"}>
          <legend class="block text-xs font-medium text-body mb-3">
            Group sync mode
          </legend>
          <% group_sync_mode = get_field(@form.source, :group_sync_mode) %>
          <div class="grid gap-3 md:grid-cols-3">
            <label class={[
              "flex flex-col p-3 border rounded cursor-pointer transition-all",
              if(group_sync_mode == :all,
                do: "border-brand bg-raised",
                else: "border-border hover:border-border-emphasis"
              )
            ]}>
              <input
                type="radio"
                name={@form[:group_sync_mode].name}
                value="all"
                checked={group_sync_mode == :all}
                class="sr-only"
              />
              <span class="text-sm font-semibold text-heading mb-1">
                All groups
              </span>
              <span class="text-xs text-body">
                All groups from your directory will be synced.
                <strong class="block mt-1">Default.</strong>
              </span>
            </label>

            <label class={[
              "flex flex-col p-3 border rounded cursor-pointer transition-all",
              if(group_sync_mode == :filtered,
                do: "border-brand bg-raised",
                else: "border-border hover:border-border-emphasis"
              )
            ]}>
              <input
                type="radio"
                name={@form[:group_sync_mode].name}
                value="filtered"
                checked={group_sync_mode == :filtered}
                class="sr-only"
              />
              <span class="text-sm font-semibold text-heading mb-1">
                Filtered groups
              </span>
              <span class="text-xs text-body">
                Only groups whose name starts with
                <code class="text-xs"><strong>[firezone-sync]</strong></code>
                or email starts with <code class="text-xs"><strong>firezone-sync</strong></code>
                will be synced.
              </span>
            </label>

            <label class={[
              "flex flex-col p-3 border rounded cursor-pointer transition-all",
              if(group_sync_mode == :disabled,
                do: "border-brand bg-raised",
                else: "border-border hover:border-border-emphasis"
              )
            ]}>
              <input
                type="radio"
                name={@form[:group_sync_mode].name}
                value="disabled"
                checked={group_sync_mode == :disabled}
                class="sr-only"
              />
              <span class="text-sm font-semibold text-heading mb-1">
                Disabled
              </span>
              <span class="text-xs text-body">
                No groups will be synced from your directory.
              </span>
            </label>
          </div>
        </fieldset>

        <div :if={@type == "google"} class="mt-4 flex items-start justify-between gap-4">
          <div>
            <span class="text-sm font-medium text-heading">
              Sync Organization Units
            </span>
            <p class="mt-1 text-xs text-subtle">
              Sync Google Workspace organizational units as groups. <strong>Note:</strong>
              When enabled, all org units and active users will be synced.
            </p>
          </div>
          <input type="hidden" name={@form[:orgunit_sync_enabled].name} value="false" />
          <Core.toggle
            id={@form[:orgunit_sync_enabled].id}
            name={@form[:orgunit_sync_enabled].name}
            value="true"
            checked={get_field(@form.source, :orgunit_sync_enabled)}
          />
        </div>

        <div :if={@type == "google"} class="mt-4 flex items-start justify-between gap-4">
          <div>
            <span class="text-sm font-medium text-heading">
              Sync all domains
            </span>
            <p class="mt-1 text-xs text-subtle">
              Sync groups and their members from every domain in your Google Workspace account.
              Leave this off to sync only your primary domain{primary_domain_hint(@form)}.
              Turn it on if your account has additional domains and you want those users in
              Firezone too.
            </p>
          </div>
          <input type="hidden" name={@form[:sync_all_domains].name} value="false" />
          <Core.toggle
            id={@form[:sync_all_domains].id}
            name={@form[:sync_all_domains].name}
            value="true"
            checked={get_field(@form.source, :sync_all_domains)}
          />
        </div>

        <div :if={@type == "okta"}>
          <label
            for={@form[:okta_domain].id}
            class="block text-xs font-medium text-body mb-1.5"
          >
            Okta Domain <span class="text-error">*</span>
          </label>
          <Form.input
            field={@form[:okta_domain]}
            type="text"
            autocomplete="off"
            phx-debounce="300"
            data-1p-ignore
            required
          />
          <p class="mt-1 text-xs text-subtle">
            Enter your fully-qualified Okta organization domain (e.g., example.okta.com).
          </p>
        </div>

        <div :if={@type == "okta"}>
          <label
            for={@form[:client_id].id}
            class="block text-xs font-medium text-body mb-1.5"
          >
            Client ID <span class="text-error">*</span>
          </label>
          <Form.input
            field={@form[:client_id]}
            type="text"
            autocomplete="off"
            phx-debounce="300"
            data-1p-ignore
            required
          />
          <p class="mt-1 text-xs text-subtle">
            Enter the Client ID from your Okta application settings.
          </p>
        </div>

        <div
          :if={@type == "okta"}
          class="p-4 border border-border bg-raised rounded"
        >
          <div class="flex items-center justify-between mb-4">
            <div class="flex-1">
              <h3 class="text-sm font-semibold text-heading">Public Key (JWK)</h3>
              <p class="mt-1 text-xs text-body">
                Generate a keypair and copy the public key to your Okta application settings.
              </p>
            </div>
            <div class="ml-4">
              <Form.button
                type="button"
                phx-click="generate_keypair"
                icon="ri-key-line"
                style="primary"
                size="sm"
              >
                Generate Keypair
              </Form.button>
            </div>
          </div>

          <%= if Map.get(assigns, :public_jwk) do %>
            <div class="mt-4">
              <JSONView.json_view id="okta-public-jwk" value={@public_jwk} />
              <p class="mt-2 text-xs text-subtle">
                Copy this public key and add it to your Okta application's JWKS configuration.
              </p>
            </div>
          <% else %>
            <p class="text-sm text-subtle italic">
              No keypair generated yet. Click "Generate Keypair" to create one.
            </p>
          <% end %>
        </div>

        <div
          :if={@type == "okta" and @form.source.data.id}
          class="p-4 border border-border bg-raised rounded"
        >
          <div class="flex items-center justify-between gap-3">
            <h3 class="text-sm font-semibold text-heading">Event Hook</h3>
            <.okta_event_hook_status directory={@form.source.data} />
          </div>
          <p class="mt-1 text-xs text-body">
            An event hook in Okta sends changes to Firezone as they happen. No extra API scopes
            are needed.
          </p>
          <.okta_event_hook_details
            directory={@form.source.data}
            setup_tab={@okta_setup_tab}
          />
        </div>

        <div
          :if={@type in ["google", "entra", "okta"]}
          class="p-4 border border-border bg-raised rounded"
        >
          <Core.flash :if={@verification_error} kind={:error}>
            {@verification_error}
          </Core.flash>
          <div class="flex items-center justify-between">
            <div class="flex-1">
              <h3 class="text-sm font-semibold text-heading">Directory Verification</h3>
              <p class="mt-1 text-xs text-body">
                {verification_help_text(@form, @type)}
              </p>
            </div>
            <div class="ml-4">
              <.verification_status_badge
                id="verify-button"
                form={@form}
                verifying={@verifying}
                type={@type}
              />
            </div>
          </div>

          <div class="mt-4 pt-4 border-t border-border space-y-3">
            <.verification_fields_status type={@type} form={@form} />
            <.reset_verification_button form={@form} />
          </div>
        </div>
      </div>
    </.form>
    """
  end

  defp verification_help_text(form, _type) do
    if verified?(form) do
      "This directory has been successfully verified."
    else
      "Verify your directory configuration by clicking \"Verify Now\"."
    end
  end

  attr :id, :string, required: true
  attr :form, :any, required: true
  attr :verifying, :boolean, required: true
  attr :type, :string, required: true

  defp verification_status_badge(assigns) do
    # Entra and Google open a new window for user-bound authorization.
    button_attrs =
      if assigns.type in ["entra", "google"] do
        [icon: "ri-external-link-line"]
      else
        []
      end

    assigns =
      assigns
      |> assign(:button_attrs, button_attrs)
      |> assign(:opens_url?, assigns.type in ["entra", "google"])

    ~H"""
    <div id={@id <> "-open-url"} phx-hook={@opens_url? && "OpenURL"}>
      <div
        :if={verified?(@form)}
        class="flex items-center text-success bg-success-light px-4 py-2 rounded-sm"
      >
        <Core.icon name="ri-checkbox-circle-line" class="h-5 w-5 mr-2" />
        <span class="font-medium">Verified</span>
      </div>
      <Form.button
        :if={not verified?(@form) and ready_to_verify?(@form) and not @verifying}
        type="button"
        id={@id <> "-verify-button"}
        style="primary"
        phx-click="start_verification"
        data-open-url-reserve={@type == "google"}
        {@button_attrs}
      >
        Verify Now
      </Form.button>
      <Form.button
        :if={not verified?(@form) and @verifying}
        type="button"
        style="primary"
        disabled
      >
        Verifying...
      </Form.button>
      <Form.button
        :if={not verified?(@form) and not ready_to_verify?(@form)}
        type="button"
        style="primary"
        disabled
      >
        Verify Now
      </Form.button>
    </div>
    """
  end

  defp verification_fields_status(assigns) do
    field =
      case assigns.type do
        "google" -> :domain
        "entra" -> :tenant_id
        "okta" -> :okta_domain
      end

    assigns = assign(assigns, :field, field)

    ~H"""
    <div class="flex justify-between items-center">
      <label class="text-xs font-medium text-body">
        {Phoenix.Naming.humanize(@field)}
      </label>
      <div class="text-right">
        <p class="text-xs font-semibold text-heading">
          {verification_field_display(@form.source, @field)}
        </p>
      </div>
    </div>
    """
  end

  defp verification_field_display(changeset, field) do
    if get_field(changeset, :is_verified) do
      get_field(changeset, field)
    else
      "Awaiting verification..."
    end
  end

  defp reset_verification_button(assigns) do
    ~H"""
    <div :if={verified?(@form)} class="text-right">
      <button
        type="button"
        phx-click="reset_verification"
        class="text-xs text-body hover:text-heading underline"
        title="Reset verification to reverify credentials"
      >
        Reset verification
      </button>
    </div>
    """
  end

  defp verified?(form) do
    get_field(form.source, :is_verified) == true
  end

  defp ready_to_verify?(form) do
    Enum.all?(form.source.errors, fn
      {excluded, _errors}
      when excluded in [:is_verified, :domain, :tenant_id, :okta_domain] ->
        true

      {_field, _errors} ->
        false
    end)
  end

  defp select_type_classes, do: @select_type_classes

  defp primary_domain_hint(form) do
    case get_field(form.source, :domain) do
      domain when is_binary(domain) and domain != "" -> " (#{domain})"
      _ -> ""
    end
  end

  defp titleize("google"), do: "Google"
  defp titleize("entra"), do: "Microsoft Entra"
  defp titleize("okta"), do: "Okta"

  defp directory_type(module) do
    cond do
      module.__struct__ == Entra.Directory -> "entra"
      module.__struct__ == Google.Directory -> "google"
      module.__struct__ == Okta.Directory -> "okta"
      true -> "unknown"
    end
  end

  defp put_directory_assoc(changeset, socket) do
    schema = changeset.data.__struct__
    account_id = socket.assigns.subject.account.id

    type =
      case schema do
        Google.Directory -> :google
        Entra.Directory -> :entra
        Okta.Directory -> :okta
      end

    directory_id = socket.assigns[:directory_id] || Ecto.UUID.generate()

    directory_changeset =
      %Portal.Directory{}
      |> Ecto.Changeset.change(%{
        id: directory_id,
        account_id: account_id,
        type: type
      })

    changeset
    |> put_change(:id, directory_id)
    |> put_assoc(:directory, directory_changeset)
  end

  defp submit_directory(%{assigns: %{live_action: :new, form: %{source: changeset}}} = socket) do
    changeset = put_directory_assoc(changeset, socket)

    changeset
    |> Database.insert_directory(socket.assigns.subject)
    |> queue_initial_sync(socket)
    |> handle_submit(socket)
  end

  defp submit_directory(
         %{assigns: %{live_action: :edit, form: %{source: changeset}, directory: directory}} =
           socket
       ) do
    # Re-enable directories disabled by a sync error once the administrator
    # completes verification.
    changeset =
      if directory.disabled_reason == "Sync error" and get_field(changeset, :is_verified) == true do
        changeset
        |> put_change(:is_disabled, false)
        |> put_change(:disabled_reason, nil)
        |> put_change(:error_message, nil)
        |> put_change(:errored_at, nil)
        |> put_change(:error_email_count, 0)
      else
        changeset
      end

    # Clear legacy_service_account_key for Google directories on save
    changeset =
      if changeset.data.__struct__ == Google.Directory do
        put_change(changeset, :legacy_service_account_key, nil)
      else
        changeset
      end

    changeset = forget_subscriptions_on_tenant_change(changeset, directory)

    changeset
    |> Database.update_directory(socket.assigns.subject)
    |> handle_submit(socket)
  end

  # Subscriptions belong to the tenant they were created in. Verifying against
  # another tenant deletes them there and lets the next sync recreate them.
  defp forget_subscriptions_on_tenant_change(changeset, %Entra.Directory{} = directory) do
    case get_change(changeset, :tenant_id) do
      nil ->
        changeset

      _new_tenant_id ->
        unsubscribe_webhooks(directory)

        changeset
        |> put_change(:users_subscription_id, nil)
        |> put_change(:groups_subscription_id, nil)
        |> put_change(:subscriptions_expire_at, nil)
    end
  end

  # A watch channel belongs to the Workspace customer it was opened in.
  # Verifying against another domain or admin closes it and lets the next
  # sync open a fresh one.
  defp forget_subscriptions_on_tenant_change(changeset, %Google.Directory{} = directory) do
    if get_change(changeset, :domain) || get_change(changeset, :impersonation_email) do
      unsubscribe_webhooks(directory)

      changeset
      |> put_change(:users_channel_id, nil)
      |> put_change(:users_resource_id, nil)
      |> put_change(:channel_expires_at, nil)
    else
      changeset
    end
  end

  defp forget_subscriptions_on_tenant_change(changeset, _directory), do: changeset

  defp queue_initial_sync(
         {:ok, %{is_verified: true, is_disabled: false} = directory} = result,
         %{assigns: %{account: %{features: %{idp_sync: true}}}}
       ) do
    args = %{"account_id" => directory.account_id, "directory_id" => directory.id}

    case Oban.insert(sync_module(directory).new(args)) do
      {:ok, _job} ->
        result

      {:error, reason} ->
        Logger.info("Failed to enqueue initial directory sync job",
          id: directory.id,
          reason: inspect(reason)
        )

        result
    end
  end

  defp queue_initial_sync(result, _socket), do: result

  defp delete_okta_key(%Okta.Directory{key_id: key_id, id: id}) when is_binary(key_id) do
    case Portal.Workers.DeleteOktaKey.insert(key_id) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to enqueue Okta key deletion", id: id, reason: inspect(reason))
    end
  end

  defp delete_okta_key(_directory), do: :ok

  defp update_webhooks(directory, true), do: unsubscribe_webhooks(directory)
  defp update_webhooks(directory, false), do: subscribe_webhooks(directory)

  defp unsubscribe_webhooks(%Entra.Directory{} = directory) do
    ids =
      Enum.reject([directory.users_subscription_id, directory.groups_subscription_id], &is_nil/1)

    if ids != [] do
      args = %{
        "action" => "delete",
        "account_id" => directory.account_id,
        "directory_id" => directory.id,
        "tenant_id" => directory.tenant_id,
        "subscription_ids" => ids
      }

      case Oban.insert(Entra.Subscriptions.new(args)) do
        {:ok, _job} ->
          :ok

        {:error, reason} ->
          Logger.info("Failed to enqueue Entra webhook cleanup job",
            id: directory.id,
            reason: inspect(reason)
          )
      end
    end

    :ok
  end

  defp unsubscribe_webhooks(%Google.Directory{users_channel_id: channel_id} = directory)
       when is_binary(channel_id) do
    args = %{
      "action" => "stop",
      "account_id" => directory.account_id,
      "directory_id" => directory.id,
      "impersonation_email" => directory.impersonation_email,
      "channel_id" => channel_id,
      "resource_id" => directory.users_resource_id
    }

    case Oban.insert(Google.Subscriptions.new(args)) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.info("Failed to enqueue Google webhook cleanup job",
          id: directory.id,
          reason: inspect(reason)
        )
    end

    :ok
  end

  defp unsubscribe_webhooks(_directory), do: :ok

  defp subscribe_webhooks(%Entra.Directory{} = directory) do
    args = %{
      "account_id" => directory.account_id,
      "directory_id" => directory.id,
      "action" => "ensure"
    }

    case Oban.insert(Entra.Subscriptions.new(args)) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.info("Failed to enqueue Entra webhook subscription job",
          id: directory.id,
          reason: inspect(reason)
        )
    end

    :ok
  end

  defp subscribe_webhooks(%Google.Directory{} = directory) do
    args = %{
      "account_id" => directory.account_id,
      "directory_id" => directory.id,
      "action" => "ensure"
    }

    case Oban.insert(Google.Subscriptions.new(args)) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.info("Failed to enqueue Google webhook subscription job",
          id: directory.id,
          reason: inspect(reason)
        )
    end

    :ok
  end

  defp subscribe_webhooks(_directory), do: :ok

  defp handle_submit(
         {:ok, %Okta.Directory{} = directory},
         %{assigns: %{live_action: :new}} = socket
       ) do
    {:noreply,
     socket
     |> init()
     |> put_flash(
       :success,
       "Directory saved. Create the event hook in Okta to get changes as they happen."
     )
     |> push_patch(
       to: ~p"/#{socket.assigns.account}/settings/directory_sync/okta/#{directory.id}/hook"
     )}
  end

  defp handle_submit({:ok, _directory}, socket) do
    {:noreply,
     socket
     |> init()
     |> put_flash(:success, "Directory saved successfully.")
     |> push_patch(to: ~p"/#{socket.assigns.account}/settings/directory_sync")}
  end

  defp handle_submit({:error, :reauthentication_required}, socket) do
    {:noreply, Reauthentication.redirect_to_sign_in(socket)}
  end

  defp handle_submit({:error, changeset}, socket) do
    verification_error = verification_errors(changeset)
    {:noreply, assign(socket, verification_error: verification_error, form: to_form(changeset))}
  end

  defp verification_errors(changeset) do
    changeset.errors
    |> Enum.filter(fn {field, _error} ->
      field in [:domain, :tenant_id, :okta_domain]
    end)
    |> Enum.map_join(" ", fn {_field, {message, _opts}} -> message end)
  end

  defp start_verification(%{assigns: %{type: "google"}} = socket) do
    changeset = socket.assigns.form.source
    impersonation_email = get_field(changeset, :impersonation_email)

    result =
      with {:ok, access_token} <-
             Google.APIClient.get_access_token(impersonation_email),
           {:ok, %Req.Response{status: 200, body: customer}} <-
             Google.APIClient.get_customer(access_token),
           {:ok, workspace_customer_id, domain} <- google_customer_identity(customer),
           :ok <- Google.APIClient.test_connection(access_token, domain),
           {:ok, %{config: config}} <-
             PortalWeb.OIDC.setup_verification("google_directory_sync", []),
           verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false),
           verification_ref = Ecto.UUID.generate(),
           lv_pid_string = PortalWeb.OIDC.serialize_pid(self()),
           state_token <-
             PortalWeb.OIDC.sign_verification_state(
               lv_pid_string,
               PortalWeb.OIDC.verification_state_type("google_directory_sync"),
               %{
                 verification_ref: verification_ref,
                 session: PortalWeb.OIDC.verification_session(socket.assigns.subject)
               }
             ),
           {:ok, uri} <-
             PortalWeb.OIDC.build_verification_uri(
               "google_directory_sync",
               config,
               verifier,
               state_token
             ) do
        verification = %{
          type: "google_directory_sync",
          config: config,
          verifier: verifier,
          verification_ref: verification_ref,
          workspace_customer_id: workspace_customer_id,
          impersonation_email: impersonation_email
        }

        {:ok, verification, uri}
      end

    case result do
      {:ok, verification, uri} ->
        socket =
          assign(socket,
            active_verification: nil,
            pending_verification: verification,
            verification_error: nil
          )

        {:noreply, push_event(socket, "open_url", %{url: uri})}

      error ->
        msg = parse_google_verification_error(error)

        socket =
          socket
          |> assign(verification_error: msg, verifying: false)
          |> push_event("close_open_url", %{})

        {:noreply, socket}
    end
  end

  defp start_verification(%{assigns: %{type: "entra"}} = socket) do
    with {:ok, %{config: config}} <- PortalWeb.OIDC.setup_verification("entra_directory_sync", []),
         verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false),
         verification_ref = Ecto.UUID.generate(),
         lv_pid_string = PortalWeb.OIDC.serialize_pid(self()),
         state_token <-
           PortalWeb.OIDC.sign_verification_state(
             lv_pid_string,
             PortalWeb.OIDC.verification_state_type("entra_directory_sync"),
             %{
               verification_ref: verification_ref,
               session: PortalWeb.OIDC.verification_session(socket.assigns.subject)
             }
           ),
         {:ok, uri} <-
           PortalWeb.OIDC.build_verification_uri(
             "entra_directory_sync",
             config,
             verifier,
             state_token
           ) do
      verification = %{
        config: config,
        verifier: verifier,
        verification_ref: verification_ref
      }

      socket =
        assign(socket, active_verification: nil, pending_verification: verification)

      {:noreply, push_event(socket, "open_url", %{url: uri})}
    else
      {:error, reason} ->
        {:noreply, assign(socket, verification_error: verification_start_error_message(reason))}
    end
  end

  defp start_verification(%{assigns: %{type: "okta"}} = socket) do
    changeset = socket.assigns.form.source
    okta_domain = get_field(changeset, :okta_domain)
    client_id = get_field(changeset, :client_id)

    client =
      Okta.APIClient.new(%Okta.Directory{
        okta_domain: okta_domain,
        client_id: client_id,
        private_key_jwk: get_field(changeset, :private_key_jwk),
        key_id: get_field(changeset, :key_id),
        kid: get_field(changeset, :kid)
      })

    result =
      with {:ok, access_token} <- Okta.APIClient.fetch_access_token(client),
           :ok <- Okta.APIClient.test_connection(client, access_token) do
        :ok
      end

    case result do
      :ok ->
        changeset = put_change(changeset, :is_verified, true)

        {:noreply,
         assign(socket, form: to_form(changeset), verification_error: nil, verifying: false)}

      error ->
        msg = parse_okta_verification_error(error)
        {:noreply, assign(socket, verification_error: msg, verifying: false)}
    end
  end

  defp google_customer_identity(%{"id" => customer_id, "customerDomain" => domain})
       when is_binary(customer_id) and customer_id != "" and is_binary(domain) and domain != "" do
    {:ok, customer_id, domain}
  end

  defp google_customer_identity(_customer), do: {:error, :invalid_google_customer}

  defp clear_verification_if_trigger_fields_changed(changeset) do
    fields = [:impersonation_email, :okta_domain, :client_id, :private_key_jwk, :kid, :tenant_id]

    if Enum.any?(fields, &get_change(changeset, &1)) do
      put_change(changeset, :is_verified, false)
    else
      changeset
    end
  end

  defp changeset(struct, attrs) do
    schema = struct.__struct__

    cast(struct, attrs, Map.get(@fields, schema))
    |> schema.changeset()
  end

  # In the vault the key is made there and only its public half comes back. Otherwise the keypair
  # is made here and kept in the database.
  defp new_okta_keypair(socket) do
    if Okta.KeyVault.enabled?() do
      directory_id = socket.assigns[:directory_id] || socket.assigns.directory.id

      with {:ok, %{key_id: key_id, public_jwk: public_jwk}} <-
             Okta.KeyVault.create_key(directory_id) do
        {:ok, %{"private_key_jwk" => nil, "key_id" => key_id, "kid" => public_jwk["kid"]},
         public_jwk}
      end
    else
      keypair = JWK.generate_jwk_and_jwks()

      {:ok, %{"private_key_jwk" => keypair.jwk, "key_id" => nil, "kid" => keypair.kid},
       JWK.extract_public_key_components(keypair.jwk)}
    end
  end

  defp okta_public_jwk(%Okta.Directory{private_key_jwk: %{} = jwk}),
    do: JWK.extract_public_key_components(jwk)

  defp okta_public_jwk(%Okta.Directory{key_id: key_id}) when is_binary(key_id) do
    case Okta.KeyVault.fetch_public_jwk(key_id) do
      {:ok, public_jwk} -> public_jwk
      {:error, _reason} -> nil
    end
  end

  defp okta_public_jwk(_directory), do: nil

  # A key made for a directory that is never saved would stay in the vault. The key of a saved
  # directory is only replaced, never deleted here.
  defp discard_unsaved_okta_key(%{assigns: %{live_action: :new, form: %{source: changeset}}}) do
    with %Ecto.Changeset{data: %Okta.Directory{}} <- changeset,
         key_id when is_binary(key_id) <- get_field(changeset, :key_id) do
      Portal.Workers.DeleteOktaKey.insert(key_id)
    end

    :ok
  end

  defp discard_unsaved_okta_key(_socket), do: :ok

  defp preserve_programmatic_fields(changeset, attrs) do
    attrs = Map.drop(attrs, Enum.map(@programmatic_fields, &to_string/1))

    Enum.reduce(@programmatic_fields, attrs, fn field, acc ->
      case Map.fetch(changeset.changes, field) do
        {:ok, value} -> Map.put(acc, to_string(field), value)
        :error -> acc
      end
    end)
  end

  defp parse_google_verification_error({:ok, %Req.Response{status: 400, body: body}}) do
    error_type = body["error"]
    error_description = body["error_description"]

    case {error_type, error_description} do
      {"invalid_grant", "Invalid email or User ID"} ->
        "Invalid service account email or user ID. Please check your service account configuration and ensure the email address is correct."

      {"invalid_grant", description} when is_binary(description) ->
        "Authentication failed: #{description}"

      {_, description} when is_binary(description) ->
        description

      _ ->
        "HTTP 400 Bad Request. Please check your configuration."
    end
  end

  defp parse_google_verification_error({:ok, %Req.Response{status: 401, body: body}}) do
    google_error_message(body) ||
      "HTTP 401 error during verification. Ensure all scopes are granted for the service account."
  end

  defp parse_google_verification_error({:ok, %Req.Response{status: 403, body: body}}) do
    google_error_message(body) ||
      "HTTP 403 error during verification. Ensure the service account has admin privileges and the admin SDK API is enabled."
  end

  defp parse_google_verification_error({:ok, %Req.Response{status: 404, body: body}}) do
    error_message = google_error_message(body)

    if error_message do
      "Resource not found: #{error_message}"
    else
      "HTTP 404 Not Found. The requested Google API resource or endpoint was not found. Please verify your configuration."
    end
  end

  defp parse_google_verification_error({:ok, %Req.Response{status: status}})
       when status >= 500 do
    "Google service is currently unavailable (HTTP #{status}). Please try again later."
  end

  defp parse_google_verification_error({:error, %Req.TransportError{reason: reason}}) do
    Logger.info("Transport error while verifying Google directory", error: inspect(reason))

    "Transport error while attempting to connect to Google.  We're looking into this"
  end

  defp parse_google_verification_error({:error, {stage, reason}})
       when stage in [:workload_identity_token_exchange, :service_account_sign_jwt] do
    parse_google_verification_error({:error, reason})
  end

  defp parse_google_verification_error({:error, %Req.Response{} = response}) do
    parse_google_verification_error({:ok, response})
  end

  defp parse_google_verification_error({:error, :incomplete_workload_identity_configuration}) do
    "Google Workspace workload identity configuration is incomplete. GOOGLE_SERVICE_ACCOUNT_EMAIL, GOOGLE_WORKLOAD_IDENTITY_PROVIDER, and GOOGLE_WORKLOAD_IDENTITY_AUDIENCE must be configured together. Please contact your administrator."
  end

  defp parse_google_verification_error({:error, :service_account_not_configured}) do
    "No Google Workspace credentials are configured for this deployment. Please contact your administrator."
  end

  defp parse_google_verification_error({:error, :invalid_google_customer}) do
    "Google returned invalid Workspace customer information. Please verify the impersonation account and try again."
  end

  defp parse_google_verification_error({:error, reason}) when is_exception(reason) do
    "Failed to verify directory access: #{Exception.message(reason)}"
  end

  defp parse_google_verification_error({:error, reason}) do
    "Failed to verify directory access: #{inspect(reason)}"
  end

  defp parse_google_verification_error(error) do
    Logger.error("Unknown Google verification error", error: inspect(error))

    "Unknown error during verification. Please try again. If the problem persists, contact support."
  end

  defp google_error_message(body) when is_map(body) do
    body["error_description"] ||
      case body["error"] do
        %{"message" => message} when is_binary(message) -> message
        _ -> nil
      end
  end

  defp google_error_message(_body), do: nil

  # Standard HTTP errors - delegate to ErrorCodes
  defp parse_okta_verification_error({:error, %Req.Response{status: status, body: body}})
       when is_map(body) and map_size(body) > 0 do
    Portal.Okta.ErrorCodes.format_error(status, body)
  end

  # Special case: 403 with empty body has error in WWW-Authenticate header
  defp parse_okta_verification_error(
         {:error, %Req.Response{status: 403, body: "", headers: headers}}
       ) do
    headers
    |> extract_www_authenticate_header()
    |> parse_www_authenticate_error()
  end

  defp parse_okta_verification_error({:error, %Req.Response{status: status}}) do
    Portal.Okta.ErrorCodes.format_error(status, nil)
  end

  defp parse_okta_verification_error({:error, :empty, resource})
       when resource in [:apps, :users, :groups] do
    Portal.Okta.ErrorCodes.empty_resource_message(resource)
  end

  defp parse_okta_verification_error({:error, %Req.TransportError{} = error}) do
    Logger.info(Portal.DirectorySync.ErrorHandler.format_transport_error(error))
    "Transport error while contacting Okta API.  Please try again"
  end

  defp parse_okta_verification_error({:error, reason}) when is_exception(reason) do
    "Failed to verify directory access: #{Exception.message(reason)}"
  end

  defp parse_okta_verification_error({:error, reason}) do
    "Failed to verify directory access: #{inspect(reason)}"
  end

  defp parse_okta_verification_error(error) do
    Logger.error("Unknown Okta verification error", error: inspect(error))
    "Unknown error during verification. Please try again."
  end

  defp directory_identifier("google", directory) do
    directory.domain
  end

  defp directory_identifier("entra", directory) do
    directory.tenant_id
  end

  defp directory_identifier("okta", directory) do
    directory.okta_domain
  end

  defp extract_www_authenticate_header(headers) do
    headers
    |> Map.get("www-authenticate", [])
    |> List.first("")
    |> parse_www_authenticate_params()
  end

  defp parse_www_authenticate_params(header_value) do
    header_value
    |> String.split(",", trim: true)
    |> Enum.map(&split_kv/1)
    |> Map.new()
  end

  defp parse_www_authenticate_error(%{"error" => "insufficient_scope"}) do
    "The access token does not contain the required scopes."
  end

  defp parse_www_authenticate_error(%{"error_description" => description})
       when is_binary(description) do
    description
  end

  defp parse_www_authenticate_error(_) do
    "An unknown error occurred"
  end

  defp split_kv(item) do
    [key, value] = String.split(item, "=", parts: 2)

    clean_value =
      value
      |> String.trim()
      |> String.trim_leading("\"")
      |> String.trim_trailing("\"")

    {String.trim(key), clean_value}
  end

  defp sync_module(%Entra.Directory{}), do: Entra.Sync
  defp sync_module(%Google.Directory{}), do: Google.Sync
  defp sync_module(%Okta.Directory{}), do: Okta.Sync

  defp toggle_directory(directory, socket) do
    new_disabled_state = not directory.is_disabled
    account = socket.assigns.account

    # Check if trying to enable a directory without the IDP_SYNC feature
    if new_disabled_state == false && not account.features.idp_sync do
      {:noreply,
       put_flash(
         socket,
         :error,
         "Directory sync is available on the Enterprise plan. Please upgrade your plan."
       )}
    else
      changeset = toggle_directory_changeset(directory, new_disabled_state)
      action = if(new_disabled_state, do: "disabled", else: "enabled")

      case Database.update_directory(changeset, socket.assigns.subject) do
        {:ok, _directory} ->
          update_webhooks(directory, new_disabled_state)

          {:noreply,
           socket
           |> init()
           |> put_flash(:success, "Directory #{action} successfully.")}

        {:error, reason} ->
          Logger.info("Failed to toggle directory: #{inspect(reason)}")
          {:noreply, put_flash(socket, :error, "Failed to update directory.")}
      end
    end
  end

  defp stale_event?("submit_directory", %{live_action: action}) when action not in [:new, :edit],
    do: true

  defp stale_event?(_event, _assigns), do: false

  defmodule Database do
    alias Portal.{Entra, Google, Okta, Safe}
    import Ecto.Query

    def list_all_directories(subject) do
      [
        Entra.Directory |> Safe.scoped(subject) |> Safe.all(),
        Google.Directory |> Safe.scoped(subject) |> Safe.all(),
        Okta.Directory |> Safe.scoped(subject) |> Safe.all()
      ]
      |> List.flatten()
      |> enrich_with_job_status()
      |> enrich_with_sync_stats(subject)
    end

    def get_directory!(schema, id, subject) do
      from(d in schema, where: d.id == ^id)
      |> Safe.scoped(subject)
      |> Safe.one!()
    end

    def insert_directory(changeset, subject) do
      changeset
      |> Safe.scoped(subject)
      |> Safe.insert()
    end

    def update_directory(changeset, subject) do
      changeset
      |> Safe.scoped(subject)
      |> Safe.update()
    end

    def delete_directory(directory, subject) do
      # Delete the parent Portal.Directory, which will CASCADE delete the child
      parent =
        from(d in Portal.Directory, where: d.id == ^directory.id)
        |> Safe.scoped(subject)
        |> Safe.one!()

      parent |> Safe.scoped(subject) |> Safe.delete()
    end

    def count_deletion_stats(directory, subject) do
      directory_id = directory.id

      actors_count =
        from(a in Portal.Actor,
          where: a.created_by_directory_id == ^directory_id
        )
        |> Safe.scoped(subject)
        |> Safe.aggregate(:count)

      identities_count =
        from(ei in Portal.ExternalIdentity,
          where: ei.directory_id == ^directory_id
        )
        |> Safe.scoped(subject)
        |> Safe.aggregate(:count)

      groups_count =
        from(g in Portal.Group,
          where: g.directory_id == ^directory_id
        )
        |> Safe.scoped(subject)
        |> Safe.aggregate(:count)

      policies_count =
        from(p in Portal.Policy,
          join: g in Portal.Group,
          on: p.group_id == g.id and p.account_id == g.account_id,
          where: g.directory_id == ^directory_id
        )
        |> Safe.scoped(subject)
        |> Safe.aggregate(:count)

      %{
        actors: actors_count,
        identities: identities_count,
        groups: groups_count,
        policies: policies_count
      }
    end

    def reload(nil, _subject), do: nil

    def reload(directory, subject) do
      # Reload the directory with fresh data
      schema = directory.__struct__

      from(d in schema, where: d.id == ^directory.id)
      |> Safe.scoped(subject)
      |> Safe.one()
    end

    defp enrich_with_job_status(directories) do
      # Get all directory IDs
      directory_ids = Enum.map(directories, & &1.id)

      # Query for active sync jobs for all directory types
      # Note: Oban.Job doesn't have account_id - security is ensured by
      # filtering on directory_ids which are already scoped to the account
      sync_workers = [Portal.Entra.Sync, Portal.Google.Sync, Portal.Okta.Sync]

      active_jobs =
        [worker: sync_workers, state: [:available, :executing, :scheduled]]
        |> Oban.Job.query()
        |> where([j], fragment("?->>'directory_id'", j.args) in ^directory_ids)
        |> order_by([j], desc: j.inserted_at)
        |> Safe.unscoped()
        |> Safe.all()
        |> Enum.map(fn job -> {job.args["directory_id"], job} end)
        |> Map.new()

      # Query for most recent completed job per directory
      completed_jobs =
        [worker: sync_workers, state: [:completed, :discarded, :cancelled, :retryable]]
        |> Oban.Job.query()
        |> where([j], fragment("?->>'directory_id'", j.args) in ^directory_ids)
        |> order_by([j], desc: j.completed_at)
        |> Safe.unscoped()
        |> Safe.all()
        |> Enum.uniq_by(& &1.args["directory_id"])
        |> Enum.map(fn job -> {job.args["directory_id"], job} end)
        |> Map.new()

      # Add has_active_job, is_legacy, and most_recent_job fields
      # most_recent_job is the active job if one exists, otherwise the last completed job
      Enum.map(directories, fn dir ->
        active_job = Map.get(active_jobs, dir.id)
        completed_job = Map.get(completed_jobs, dir.id)
        most_recent_job = active_job || completed_job

        dir
        |> Map.put(:has_active_job, active_job != nil)
        |> Map.put(:is_legacy, Map.get(dir, :legacy_service_account_key) != nil)
        |> Map.put(:most_recent_job, job_to_map(most_recent_job))
      end)
    end

    defp job_to_map(nil), do: nil

    defp job_to_map(job) do
      now = DateTime.utc_now()
      seconds = DateTime.diff(job.completed_at || now, job.inserted_at, :second)

      %{
        directory_id: job.args["directory_id"],
        state: job.state,
        completed_at: job.completed_at,
        inserted_at: job.inserted_at,
        elapsed_seconds: seconds,
        errors: job.errors
      }
    end

    defp enrich_with_sync_stats(directories, subject) do
      directory_ids = Enum.map(directories, & &1.id)

      # Count actors per directory (actors that have identities from this directory)
      actors_counts =
        from(ei in Portal.ExternalIdentity,
          where: ei.directory_id in ^directory_ids,
          group_by: ei.directory_id,
          select: {ei.directory_id, count(ei.actor_id, :distinct)}
        )
        |> Safe.scoped(subject)
        |> Safe.all()
        |> Map.new()

      # Count groups per directory
      groups_counts =
        from(g in Portal.Group,
          where: g.directory_id in ^directory_ids,
          group_by: g.directory_id,
          select: {g.directory_id, count(g.id)}
        )
        |> Safe.scoped(subject)
        |> Safe.all()
        |> Map.new()

      Enum.map(directories, fn dir ->
        dir
        |> Map.put(:actors_count, Map.get(actors_counts, dir.id, 0))
        |> Map.put(:groups_count, Map.get(groups_counts, dir.id, 0))
      end)
    end
  end
end
