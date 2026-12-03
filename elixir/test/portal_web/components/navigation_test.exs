defmodule PortalWeb.Components.NavigationTest do
  use PortalWeb.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures

  setup do
    account = account_fixture()
    actor = admin_actor_fixture(account: account)
    %{account: account, actor: actor}
  end

  describe "account menu" do
    setup %{conn: conn, account: account, actor: actor} do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      %{lv: lv, html: html}
    end

    test "is in the sidebar and no top bar is rendered", %{lv: lv, html: html} do
      refute html =~ "<header"
      assert has_element?(lv, "#sidebar #user-menu-button[data-popover-placement=top]")
      assert has_element?(lv, "#sidebar #user-menu-dropdown")
    end

    test "renders the theme picker with all three options", %{lv: lv} do
      assert has_element?(lv, "#user-menu-dropdown #theme-toggle[phx-hook=ThemeToggle]")

      for theme <- ~w[system light dark] do
        assert has_element?(
                 lv,
                 "#theme-toggle [data-theme-option=#{theme}][role=radio]"
               )
      end
    end

    test "links to Docs and Status in a new tab", %{lv: lv} do
      for {label, href} <- [
            {"Docs", "https://www.firezone.dev/kb?utm_source=product"},
            {"Status", "https://firezone.statuspage.io"}
          ] do
        assert has_element?(
                 lv,
                 ~s(#user-menu-dropdown a[href="#{href}"][target=_blank][rel="noopener noreferrer"]),
                 label
               )
      end
    end

    test "labels its lists by the menu button", %{html: html} do
      assert html =~ ~s(aria-labelledby="user-menu-button")
      refute html =~ ~s(aria-labelledby="user-menu-dropdown")
    end
  end

  describe "sidebar footer" do
    setup %{conn: conn, account: account, actor: actor} = context do
      Portal.Config.put_env_override(Portal.Mailer.InternalEmail,
        recipient: Map.get(context, :feedback_recipient)
      )

      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      %{lv: lv, html: html}
    end

    test "hides the Feedback button when no feedback recipient is configured", %{lv: lv} do
      refute has_element?(lv, "#support-link")
    end

    @tag feedback_recipient: "support@firezone.dev"
    test "renders the Feedback button as a sidebar item when a recipient is configured", %{
      lv: lv
    } do
      assert has_element?(lv, "#sidebar #support-link[data-sidebar-nav-item]", "Feedback")
    end

    test "renders the collapse toggle outside the sidebar so it isn't clipped", %{
      lv: lv,
      html: html
    } do
      refute has_element?(lv, "#sidebar #sidebar-toggle")

      assert has_element?(
               lv,
               ~s(#sidebar-toggle[aria-controls=sidebar][aria-label="Collapse or expand the sidebar"] [data-sidebar-chevron])
             )

      refute html =~ "Collapse</span>"
    end
  end

  describe "disconnected toast" do
    test "renders reconnecting copy", %{conn: conn, account: account, actor: actor} do
      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/actors")

      assert html =~ ~s(id="disconnected-toast")
      assert html =~ ~s(data-show-delay-ms="300")
      assert html =~ "Connection lost"
      assert html =~ "Attempting to reconnect"
      refute html =~ "We can't find the internet"
    end
  end

  describe "navigation badges" do
    test "no sidebar item or settings tab carries a badge", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/account")

      refute has_element?(lv, "[data-sidebar-badge]")
      refute has_element?(lv, "[data-settings-tab-badge]")
    end
  end

  describe "settings slide-over panels" do
    test "are anchored to the top of the viewport", %{conn: conn, account: account, actor: actor} do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/api_clients/new")

      assert has_element?(lv, "#api-client-new-panel.fixed.top-0")
      refute has_element?(lv, "#api-client-new-panel.top-14")
    end
  end
end
