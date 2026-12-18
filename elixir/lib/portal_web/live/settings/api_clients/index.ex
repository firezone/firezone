defmodule PortalWeb.Settings.ApiClients.Index do
  use PortalWeb, :live_view

  import Ecto.Changeset,
    only: [change: 1, put_change: 3, cast: 3, validate_required: 2, validate_length: 3]

  alias PortalWeb.Settings.ApiClients.Components, as: ApiClientComponents
  alias PortalWeb.Settings.Components, as: SettingsComponents

  alias Portal.{Actor, APIToken, Authentication}

  @selected_actor_events ~w[validate_edit update_actor]

  defmodule Database do
    import Ecto.Query
    alias Portal.Safe

    def list_actors_with_token(subject) do
      from(a in Portal.Actor, as: :actors)
      |> where([actors: a], a.type == :api_client)
      |> join(:left, [actors: a], t in Portal.APIToken,
        on: t.actor_id == a.id and t.account_id == a.account_id,
        as: :tokens
      )
      |> order_by([actors: a, tokens: t], asc: a.inserted_at, asc: a.id, desc: t.inserted_at)
      |> distinct([actors: a], a.id)
      |> select([actors: a, tokens: t], {a, t})
      |> Safe.scoped(subject)
      |> Safe.all()
    end

    @spec get_actor!(binary(), any()) :: Portal.Actor.t()
    def get_actor!(id, subject) do
      from(a in Portal.Actor,
        where: a.id == ^id,
        where: a.type == :api_client
      )
      |> Safe.scoped(subject)
      |> Safe.one!()
    end

    @spec fetch_token_for_actor(binary(), any()) :: Portal.APIToken.t() | nil
    def fetch_token_for_actor(actor_id, subject) do
      from(t in Portal.APIToken,
        where: t.actor_id == ^actor_id,
        order_by: [desc: t.inserted_at],
        limit: 1
      )
      |> Safe.scoped(subject)
      |> Safe.one()
    end

    @spec update_actor_and_token_scopes(Ecto.Changeset.t(), [String.t()], any()) ::
            {:ok, Portal.Actor.t()} | {:error, Ecto.Changeset.t() | :reauthentication_required}
    def update_actor_and_token_scopes(actor_changeset, scopes, subject) do
      Safe.transact(fn ->
        with {:ok, actor} <- Safe.scoped(actor_changeset, subject) |> Safe.update(),
             :ok <- maybe_update_token_scopes(actor, scopes, subject) do
          {:ok, actor}
        end
      end)
    end

    # Writes the scopes only when they change, so renaming an API client
    # does not count as a change to its tokens.
    defp maybe_update_token_scopes(actor, scopes, subject) do
      tokens =
        from(t in Portal.APIToken,
          where: t.actor_id == ^actor.id,
          where: t.account_id == ^actor.account_id
        )

      current = tokens |> select([t], t.scopes) |> Safe.scoped(subject) |> Safe.all()

      if Enum.all?(current, &same_scopes?(&1, scopes)) do
        :ok
      else
        case tokens |> Safe.scoped(subject) |> Safe.update_all(set: [scopes: scopes]) do
          {_count, nil} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end
    end

    @spec same_scopes?([String.t()], [String.t()]) :: boolean()
    def same_scopes?(left, right), do: MapSet.new(left) == MapSet.new(right)

    @spec create_api_token_with_actor(Ecto.Changeset.t(), map(), any()) ::
            {:ok, {Portal.Actor.t(), String.t()}}
            | {:error, Ecto.Changeset.t() | :reauthentication_required}
    def create_api_token_with_actor(actor_changeset, token_attrs, subject) do
      Safe.transact(fn ->
        with {:ok, actor} <- Safe.scoped(actor_changeset, subject) |> Safe.insert(),
             {:ok, encoded_token} <- Authentication.create_api_token(actor, token_attrs, subject) do
          {:ok, {actor, encoded_token}}
        end
      end)
    end

    @spec delete_token(binary(), any()) :: {:ok, Portal.APIToken.t()} | {:error, atom()}
    def delete_token(token_id, subject) do
      result =
        from(t in Portal.APIToken,
          where: t.id == ^token_id,
          where: t.expires_at > ^DateTime.utc_now() or is_nil(t.expires_at)
        )
        |> Safe.scoped(subject)
        |> Safe.one()

      case result do
        nil -> {:error, :not_found}
        {:error, :unauthorized} -> {:error, :unauthorized}
        token -> Safe.scoped(token, subject) |> Safe.delete()
      end
    end

    @spec delete_all_tokens(binary(), any()) :: any()
    def delete_all_tokens(actor_id, subject) do
      from(t in Portal.APIToken, where: t.actor_id == ^actor_id)
      |> Safe.scoped(subject)
      |> Safe.delete_all()
    end
  end

  def mount(_params, _session, socket) do
    # The static render shows a skeleton instead, so the tokens are only queried
    # once, by the connected mount.
    actors_with_tokens =
      if connected?(socket), do: Database.list_actors_with_token(socket.assigns.subject)

    socket =
      socket
      |> assign(page_title: "API Tokens")
      |> assign(actors_with_tokens: actors_with_tokens)
      |> assign(selected_actor: nil)
      |> assign(form: nil, encoded_token: nil)
      |> assign(pending_confirm: nil, open_actor_actions_id: nil)
      |> Reauthentication.require_recent_sign_in(live_actions: [:new], events: &changes_token?/3)
      |> PortalWeb.Live.Helpers.drop_stale_events(&stale_event?/2)

    {:ok, socket}
  end

  # Adding a token, or changing a token's scopes, needs a recent sign-in.
  defp changes_token?("create_token", _params, _socket), do: true

  defp changes_token?("update_actor", params, %{assigns: %{selected_token: %{scopes: current}}}),
    do: not Database.same_scopes?(current, scopes_from(params))

  defp changes_token?(_event, _params, _socket), do: false

  def handle_params(_params, _uri, %{assigns: %{live_action: :new}} = socket) do
    account = socket.assigns.account

    if Portal.Billing.can_create_api_clients?(account) do
      changeset = build_creation_changeset(%{})

      socket =
        socket
        |> assign(selected_actor: nil, encoded_token: nil, open_actor_actions_id: nil)
        |> assign(selected_token: nil, scopes: [], scopes_error: nil)
        |> assign(form: to_form(changeset, as: "api_token"))

      {:noreply, socket}
    else
      socket =
        socket
        |> put_flash(
          :error,
          "You have reached the maximum number of API tokens allowed for your account."
        )
        |> push_patch(to: ~p"/#{account}/settings/api_clients")

      {:noreply, socket}
    end
  end

  def handle_params(%{"id" => id}, _uri, %{assigns: %{live_action: :edit}} = socket) do
    actor = Database.get_actor!(id, socket.assigns.subject)
    token = Database.fetch_token_for_actor(actor.id, socket.assigns.subject)
    changeset = actor_name_changeset(actor, %{})

    socket =
      socket
      |> assign(selected_actor: actor, encoded_token: nil, open_actor_actions_id: nil)
      |> assign(selected_token: token, scopes: (token && token.scopes) || [], scopes_error: nil)
      |> assign(form: to_form(changeset, as: "actor"))

    {:noreply, socket}
  end

  def handle_params(_params, _uri, socket) do
    {:noreply,
     assign(socket,
       selected_actor: nil,
       selected_token: nil,
       scopes: [],
       scopes_error: nil,
       form: nil,
       encoded_token: nil,
       pending_confirm: nil,
       open_actor_actions_id: nil
     )}
  end

  def render(assigns) do
    ~H"""
    <div class="flex flex-col h-full" phx-window-keydown="handle_keydown" phx-key="Escape">
      <Navigation.settings_nav
        account={@account}
        current_path={@current_path}
      />

      <div class="flex-1 flex flex-col overflow-hidden">
        <div class="flex items-center justify-between px-6 py-3 border-b border-border shrink-0">
          <div class="flex items-center gap-2">
            <h2 class="text-xs font-semibold text-heading">API Tokens</h2>
            <span :if={@actors_with_tokens} class="text-xs text-subtle tabular-nums">
              {length(@actors_with_tokens)}
            </span>
          </div>
          <div class="flex items-center gap-2">
            <Navigation.docs_action show_label path="/reference/rest-api" />
            <Navigation.link
              patch={~p"/#{@account}/settings/api_clients/new"}
              class="flex items-center gap-1 px-2.5 py-1 rounded text-xs border border-border-strong text-body hover:text-heading hover:border-border-emphasis bg-surface transition-colors"
            >
              <Core.icon name="ri-add-line" class="w-3 h-3" /> Add
            </Navigation.link>
          </div>
        </div>

        <div class="flex-1 overflow-auto">
          <%= cond do %>
            <% is_nil(@actors_with_tokens) -> %>
              <SettingsComponents.skeleton id="api-tokens-skeleton" />
            <% Enum.empty?(@actors_with_tokens) -> %>
              <div class="flex items-center justify-center h-full">
                <div class="flex flex-col items-center gap-3 py-16">
                  <div class="w-9 h-9 rounded-lg border border-border bg-raised flex items-center justify-center">
                    <Core.icon name="ri-key-line" class="w-5 h-5 text-subtle" />
                  </div>
                  <div class="text-center">
                    <p class="text-sm font-medium text-heading">No API tokens yet</p>
                    <p class="text-xs text-subtle mt-0.5">
                      No API tokens have been configured.
                    </p>
                  </div>
                  <Navigation.link
                    patch={~p"/#{@account}/settings/api_clients/new"}
                    class="flex items-center gap-1 px-2.5 py-1 rounded text-xs border border-border-strong text-body hover:text-heading hover:border-border-emphasis bg-surface transition-colors"
                  >
                    <Core.icon name="ri-add-line" class="w-3 h-3" /> Add an API token
                  </Navigation.link>
                </div>
              </div>
            <% true -> %>
              <table class="w-full text-sm border-collapse">
                <thead class="sticky top-0 z-10 bg-raised">
                  <tr class="border-b border-border-strong">
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-56">
                      Name
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-28">
                      Status
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-36">
                      Created
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-36">
                      Expires
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-36">
                      Last Used
                    </th>
                    <th class="px-6 py-2.5 text-left text-[10px] font-semibold tracking-widest uppercase text-subtle w-36">
                      Last Used IP
                    </th>
                    <th class="px-6 py-2.5 w-10"></th>
                  </tr>
                </thead>
                <tbody>
                  <.api_client_row
                    :for={{actor, token} <- @actors_with_tokens}
                    account={@account}
                    actor={actor}
                    token={token}
                    pending_confirm={@pending_confirm}
                    open_actor_actions_id={@open_actor_actions_id}
                  />
                </tbody>
              </table>
          <% end %>
        </div>
      </div>

      <!-- Creation Panel (:new) -->
      <div
        id="api-client-new-panel"
        class={[
          "fixed top-0 right-0 bottom-0 z-20 flex flex-col w-full lg:w-3/4 xl:w-1/2",
          "bg-elevated border-l border-border-strong",
          "shadow-[-4px_0px_20px_rgba(0,0,0,0.07)]",
          "transition-transform duration-200 ease-in-out",
          (@live_action == :new && "translate-x-0") || "translate-x-full"
        ]}
      >
        <div :if={@live_action == :new && @form} class="flex flex-col h-full overflow-hidden">
          <!-- Panel header -->
          <div class="shrink-0 px-5 pt-4 pb-3 border-b border-border bg-elevated">
            <div class="flex items-center justify-between gap-3">
              <h2 class="text-sm font-semibold text-heading">New API Token</h2>
              <Form.icon_button icon="ri-close-line" title="Close (Esc)" phx-click="close_panel" />
            </div>
          </div>

          <.form
            id="api-token-new-form"
            for={@form}
            phx-change="validate_new"
            phx-submit="create_token"
            class="flex flex-col flex-1 min-h-0 overflow-hidden"
          >
            <!-- Panel body -->
            <div class="flex-1 overflow-y-auto px-5 py-4 space-y-4">
              <%= if is_nil(@encoded_token) do %>
                <ApiClientComponents.api_token_creation_form
                  form={@form}
                  scopes={@scopes}
                  error={@scopes_error}
                />
              <% else %>
                <ApiClientComponents.api_token_reveal encoded_token={@encoded_token} />
              <% end %>
            </div>

            <!-- Panel footer -->
            <Form.panel_footer>
              <%= if is_nil(@encoded_token) do %>
                <Form.panel_footer_button type="button" phx-click="close_panel">
                  Cancel
                </Form.panel_footer_button>
                <Form.panel_footer_button type="submit" style="primary">
                  Create Token
                </Form.panel_footer_button>
              <% else %>
                <Form.panel_footer_button type="button" phx-click="close_reveal">
                  Done
                </Form.panel_footer_button>
              <% end %>
            </Form.panel_footer>
          </.form>
        </div>
      </div>

      <!-- Edit Panel (:edit) -->
      <div
        id="api-client-edit-panel"
        class={[
          "fixed top-0 right-0 bottom-0 z-20 flex flex-col w-full lg:w-3/4 xl:w-1/2",
          "bg-elevated border-l border-border-strong",
          "shadow-[-4px_0px_20px_rgba(0,0,0,0.07)]",
          "transition-transform duration-200 ease-in-out",
          (@live_action == :edit && "translate-x-0") || "translate-x-full"
        ]}
      >
        <div
          :if={@live_action == :edit && @selected_actor && @form}
          class="flex flex-col h-full overflow-hidden"
        >
          <Form.panel_header title="Edit API Token" />

          <.form
            id="api-token-edit-form"
            for={@form}
            phx-change="validate_edit"
            phx-submit="update_actor"
            class="flex flex-col flex-1 min-h-0 overflow-hidden"
          >
            <!-- Panel body -->
            <div class="flex-1 overflow-y-auto px-5 py-4 space-y-4">
              <Form.input
                label="Name"
                field={@form[:name]}
                placeholder="E.g. 'GitHub Actions' or 'Terraform'"
                phx-debounce="300"
                required
              />

              <ApiClientComponents.api_token_scopes scopes={@scopes} error={@scopes_error} />
            </div>

            <!-- Panel footer -->
            <Form.panel_footer>
              <Form.panel_footer_button type="button" phx-click="close_panel">
                Cancel
              </Form.panel_footer_button>
              <Form.panel_footer_button type="submit" style="primary">
                Save
              </Form.panel_footer_button>
            </Form.panel_footer>
          </.form>
        </div>
      </div>
    </div>
    """
  end

  attr :account, :any, required: true
  attr :actor, :any, required: true
  attr :token, :any, required: true
  attr :pending_confirm, :any, required: true
  attr :open_actor_actions_id, :string, default: nil

  defp api_client_row(assigns) do
    pending = assigns.pending_confirm
    is_pending_delete = pending && pending.id == assigns.actor.id && pending.action == "delete"
    is_pending_toggle = pending && pending.id == assigns.actor.id && pending.action == "toggle"

    assigns =
      assign(assigns, is_pending_delete: is_pending_delete, is_pending_toggle: is_pending_toggle)

    ~H"""
    <tr class={[
      "border-b transition-colors",
      @is_pending_delete && "border-danger/30 bg-danger-light",
      @is_pending_toggle && "border-warning/30 bg-warning-light",
      !@is_pending_delete && !@is_pending_toggle &&
        "border-border hover:bg-raised"
    ]}>
      <%= if @is_pending_delete do %>
        <td class="px-6 py-3 w-56">
          <div class="text-sm font-medium text-danger truncate">{@actor.name}</div>
          <div class="font-mono text-[10px] text-danger/80 mt-0.5 truncate">{@actor.id}</div>
        </td>
        <td colspan="6" class="px-6 py-3">
          <div class="flex items-center gap-4">
            <span class="text-xs text-danger">
              Delete this API Token? This will remove it along with all associated credentials and cannot be undone.
            </span>
            <div class="flex items-center gap-2 ml-auto shrink-0">
              <Form.button
                phx-click="cancel_confirm"
                size="xs"
              >
                Cancel
              </Form.button>
              <Form.button
                phx-click="delete"
                phx-value-id={@actor.id}
                size="xs"
                style="danger"
                class="font-medium"
              >
                Delete
              </Form.button>
            </div>
          </div>
        </td>
      <% else %>
        <%= if @is_pending_toggle do %>
          <td class="px-6 py-3 w-56">
            <div class="text-sm font-medium text-warning truncate">{@actor.name}</div>
            <div class="font-mono text-[10px] text-warning/80 mt-0.5 truncate">{@actor.id}</div>
          </td>
          <td colspan="6" class="px-6 py-3">
            <div class="flex items-center gap-4">
              <span class="text-xs text-warning">
                {if !@actor.is_disabled,
                  do: "Disable this API Token? It will no longer be able to authenticate.",
                  else: "Enable this API Token?"}
              </span>
              <div class="flex items-center gap-2 ml-auto shrink-0">
                <Form.button
                  phx-click="cancel_confirm"
                  size="xs"
                >
                  Cancel
                </Form.button>
                <Form.button
                  phx-click={if !@actor.is_disabled, do: "disable", else: "enable"}
                  phx-value-id={@actor.id}
                  size="xs"
                  style="warning"
                >
                  {if !@actor.is_disabled, do: "Disable", else: "Enable"}
                </Form.button>
              </div>
            </div>
          </td>
        <% else %>
          <td class="px-6 py-3 w-56">
            <div class="text-sm font-medium text-heading truncate">{@actor.name}</div>
            <div class="font-mono text-[10px] text-subtle mt-0.5 truncate">
              {@actor.id}
            </div>
          </td>
          <td class="px-6 py-3 w-28">
            <%= if !@actor.is_disabled do %>
              <Core.badge type="success" class="text-[10px]">
                Active
              </Core.badge>
            <% else %>
              <Core.badge class="text-[10px]">
                Disabled
              </Core.badge>
            <% end %>
          </td>
          <td class="px-6 py-3 w-36">
            <span class="text-sm text-body">
              {PortalWeb.Format.short_date(@actor.inserted_at)}
            </span>
          </td>
          <td class="px-6 py-3 w-36">
            <span class="text-sm text-body">
              {if @token, do: PortalWeb.Format.short_date(@token.expires_at), else: "—"}
            </span>
          </td>
          <td class="px-6 py-3 w-36">
            <span class="text-sm text-body">
              <%= if @token && @token.last_seen_at do %>
                <Core.relative_datetime datetime={@token.last_seen_at} />
              <% else %>
                —
              <% end %>
            </span>
          </td>
          <td class="px-6 py-3 w-36">
            <span class="text-sm text-body">
              {if @token && @token.last_seen_remote_ip, do: @token.last_seen_remote_ip, else: "—"}
            </span>
          </td>
          <td class="px-6 py-3 w-10">
            <div class="flex justify-end">
              <Core.actions_dropdown
                open={@open_actor_actions_id == @actor.id}
                close_event="close_actor_actions"
                phx-click="toggle_actor_actions"
                phx-value-id={@actor.id}
              >
                <Navigation.link
                  patch={~p"/#{@account}/settings/api_clients/#{@actor}/edit"}
                  class="flex items-center gap-2.5 w-full px-3 py-2 text-xs text-left hover:bg-raised transition-colors text-body"
                >
                  <Core.icon name="ri-pencil-line" class="w-3.5 h-3.5 shrink-0" /> Edit
                </Navigation.link>
                <div class="my-1 border-t border-border"></div>
                <button
                  phx-click="request_confirm"
                  phx-value-id={@actor.id}
                  phx-value-action="toggle"
                  class="flex items-center gap-2.5 w-full px-3 py-2 text-xs text-left hover:bg-raised transition-colors text-body"
                >
                  <Core.icon
                    name={
                      if !@actor.is_disabled,
                        do: "ri-pause-circle-line",
                        else: "ri-play-circle-line"
                    }
                    class="w-3.5 h-3.5 shrink-0"
                  />
                  {if !@actor.is_disabled, do: "Disable", else: "Enable"}
                </button>
                <div class="my-1 border-t border-border"></div>
                <button
                  phx-click="request_confirm"
                  phx-value-id={@actor.id}
                  phx-value-action="delete"
                  class="flex items-center gap-2.5 w-full px-3 py-2 text-xs text-left hover:bg-raised transition-colors text-error"
                >
                  <Core.icon name="ri-delete-bin-line" class="w-3.5 h-3.5 shrink-0" /> Delete
                </button>
              </Core.actions_dropdown>
            </div>
          </td>
        <% end %>
      <% end %>
    </tr>
    """
  end

  def handle_event("close_panel", _params, socket) do
    {:noreply, push_patch(socket, to: ~p"/#{socket.assigns.account}/settings/api_clients")}
  end

  def handle_event("close_reveal", _params, socket) do
    actors_with_tokens = Database.list_actors_with_token(socket.assigns.subject)

    socket =
      socket
      |> assign(actors_with_tokens: actors_with_tokens)
      |> push_patch(to: ~p"/#{socket.assigns.account}/settings/api_clients")

    {:noreply, socket}
  end

  def handle_event(
        "handle_keydown",
        %{"key" => "Escape"},
        %{assigns: %{live_action: action}} = socket
      )
      when action in [:new, :edit] do
    {:noreply, push_patch(socket, to: ~p"/#{socket.assigns.account}/settings/api_clients")}
  end

  def handle_event("handle_keydown", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("validate_new", params, socket) do
    scopes = scopes_from(params)

    attrs =
      params
      |> Map.get("api_token", %{})
      |> map_expires_at()
      |> Map.put("scopes", scopes)

    changeset =
      build_creation_changeset(attrs)
      |> Map.put(:action, :insert)

    socket =
      socket
      |> assign(scopes: scopes, scopes_error: nil)
      |> assign(form: to_form(changeset, as: "api_token"))

    {:noreply, socket}
  end

  def handle_event("select_scopes", %{"preset" => preset}, socket) do
    {:noreply, assign(socket, scopes: Portal.Scope.preset(preset), scopes_error: nil)}
  end

  def handle_event("create_token", params, socket) do
    account = socket.assigns.account
    scopes = scopes_from(params)

    cond do
      scopes == [] ->
        {:noreply, assign(socket, scopes: scopes, scopes_error: scopes_error(scopes))}

      Portal.Billing.can_create_api_clients?(account) ->
        do_create_token(params, scopes, socket)

      true ->
        {:noreply, billing_limit_reached(socket)}
    end
  end

  def handle_event("validate_edit", params, socket) do
    changeset =
      socket.assigns.selected_actor
      |> actor_name_changeset(Map.get(params, "actor", %{}))
      |> Map.put(:action, :update)

    socket =
      socket
      |> assign(scopes: scopes_from(params), scopes_error: nil)
      |> assign(form: to_form(changeset, as: "actor"))

    {:noreply, socket}
  end

  def handle_event("update_actor", params, socket) do
    scopes = scopes_from(params)
    changeset = actor_name_changeset(socket.assigns.selected_actor, Map.get(params, "actor", %{}))

    with [_ | _] <- scopes,
         {:ok, _actor} <-
           Database.update_actor_and_token_scopes(changeset, scopes, socket.assigns.subject) do
      actors_with_tokens = Database.list_actors_with_token(socket.assigns.subject)

      socket =
        socket
        |> assign(actors_with_tokens: actors_with_tokens)
        |> push_patch(to: ~p"/#{socket.assigns.account}/settings/api_clients")

      {:noreply, socket}
    else
      [] ->
        {:noreply, assign(socket, scopes: scopes, scopes_error: scopes_error(scopes))}

      {:error, :reauthentication_required} ->
        {:noreply, Reauthentication.redirect_to_sign_in(socket)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, form: to_form(changeset, as: "actor"), scopes: scopes)}
    end
  end

  # An api_client actor always has a token in practice; guard anyway.
  def handle_event("disable", %{"id" => id}, socket) do
    with %Actor{} = actor <- get_actor_by_id(socket, id),
         changeset = actor |> change() |> put_change(:is_disabled, true),
         {:ok, updated} <-
           Portal.Safe.scoped(changeset, socket.assigns.subject) |> Portal.Safe.update() do
      socket =
        socket
        |> assign(
          actors_with_tokens: reload_actors_with_tokens(socket),
          pending_confirm: nil,
          open_actor_actions_id: nil
        )
        |> maybe_update_selected(updated)

      {:noreply, socket}
    else
      nil -> {:noreply, socket}
    end
  end

  def handle_event("enable", %{"id" => id}, socket) do
    with %Actor{} = actor <- get_actor_by_id(socket, id),
         changeset = actor |> change() |> put_change(:is_disabled, false),
         :ok <- Portal.Billing.check_actor_enable_limits(socket.assigns.account, actor),
         {:ok, updated} <-
           Portal.Safe.scoped(changeset, socket.assigns.subject) |> Portal.Safe.update() do
      socket =
        socket
        |> assign(
          actors_with_tokens: reload_actors_with_tokens(socket),
          pending_confirm: nil,
          open_actor_actions_id: nil
        )
        |> maybe_update_selected(updated)

      {:noreply, socket}
    else
      nil ->
        {:noreply, socket}

      {:error, :api_clients_limit_reached} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "You have reached the maximum number of API tokens allowed for your account."
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to enable API token")}
    end
  end

  def handle_event("request_confirm", %{"id" => id, "action" => action}, socket) do
    {:noreply,
     assign(socket, pending_confirm: %{id: id, action: action}, open_actor_actions_id: nil)}
  end

  def handle_event("cancel_confirm", _params, socket) do
    {:noreply, assign(socket, pending_confirm: nil)}
  end

  def handle_event("toggle_actor_actions", %{"id" => id}, socket) do
    current = socket.assigns.open_actor_actions_id
    next = if current == id, do: nil, else: id

    {:noreply, assign(socket, open_actor_actions_id: next)}
  end

  def handle_event("close_actor_actions", _params, socket) do
    {:noreply, assign(socket, open_actor_actions_id: nil)}
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with %Actor{} = actor <- get_actor_by_id(socket, id),
         {:ok, _actor} <-
           Portal.Safe.scoped(actor, socket.assigns.subject) |> Portal.Safe.delete() do
      socket =
        socket
        |> assign(
          actors_with_tokens: reload_actors_with_tokens(socket),
          pending_confirm: nil,
          open_actor_actions_id: nil
        )
        |> push_patch(to: ~p"/#{socket.assigns.account}/settings/api_clients")

      {:noreply, socket}
    else
      nil -> {:noreply, socket}
    end
  end

  defp get_actor_by_id(socket, id) do
    Enum.find_value(socket.assigns.actors_with_tokens, fn {a, _t} -> a.id == id && a end)
  end

  defp reload_actors_with_tokens(socket) do
    Database.list_actors_with_token(socket.assigns.subject)
  end

  defp maybe_update_selected(socket, updated_actor) do
    case socket.assigns.selected_actor do
      %{id: id} when id == updated_actor.id -> assign(socket, selected_actor: updated_actor)
      _ -> socket
    end
  end

  defp do_create_token(params, scopes, socket) do
    attrs =
      params
      |> Map.get("api_token", %{})
      |> map_expires_at()
      |> Map.put("scopes", scopes)

    {name, token_attrs} = Map.pop(attrs, "name")
    actor_changeset = build_actor_changeset(%{"name" => name})

    case Database.create_api_token_with_actor(
           actor_changeset,
           token_attrs,
           socket.assigns.subject
         ) do
      {:ok, {_actor, encoded_token}} ->
        actors_with_tokens = Database.list_actors_with_token(socket.assigns.subject)

        socket =
          socket
          |> assign(encoded_token: encoded_token, actors_with_tokens: actors_with_tokens)

        {:noreply, socket}

      {:error, :reauthentication_required} ->
        {:noreply, Reauthentication.redirect_to_sign_in(socket)}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset, as: "api_token"))}
    end
  end

  defp billing_limit_reached(socket) do
    socket
    |> put_flash(
      :error,
      "You have reached the maximum number of API tokens allowed for your account."
    )
    |> push_patch(to: ~p"/#{socket.assigns.account}/settings/api_clients")
  end

  defp build_creation_changeset(attrs) do
    %APIToken{}
    |> cast(attrs, [:name, :expires_at, :scopes])
    |> validate_required([:name, :expires_at])
    |> Portal.Scope.validate(:scopes)
  end

  defp build_actor_changeset(attrs) do
    %Actor{type: :api_client}
    |> cast(attrs, [:name])
    |> validate_required([:name])
    |> validate_length(:name, min: 1, max: 255)
  end

  defp actor_name_changeset(actor, attrs) do
    actor
    |> cast(attrs, [:name])
    |> validate_required([:name])
    |> validate_length(:name, min: 1, max: 255)
  end

  # Read from the parameters rather than a changeset, since the edit panel is
  # bound to the actor. Expanded because a locked read box submits nothing.
  defp scopes_from(params) do
    params
    |> Map.get("api_token", %{})
    |> Map.get("scopes", [])
    |> Portal.Scope.expand()
  end

  defp scopes_error([]), do: "Select at least one permission"
  defp scopes_error(_scopes), do: nil

  defp map_expires_at(attrs) do
    Map.update(attrs, "expires_at", nil, fn
      nil -> nil
      "" -> ""
      value -> "#{value}T00:00:00.000000Z"
    end)
  end

  defp stale_event?(event, %{selected_actor: nil}) when event in @selected_actor_events, do: true
  defp stale_event?(_event, _assigns), do: false
end
