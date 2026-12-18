import React from "react";
import { createRoot, Root } from "react-dom/client";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { GeneralSettingsViewModel } from "../generated/bindings";
import GeneralSettingsPage from "./GeneralSettingsPage";

const usSettings: GeneralSettingsViewModel = {
  start_minimized: true,
  start_on_login: false,
  start_on_login_is_managed: false,
  connect_on_start: false,
  connect_on_start_is_managed: false,
  account_slug: "",
  account_slug_is_managed: false,
  control_plane: "CloudUs",
  auth_url: "https://app.firezone.dev/",
  auth_url_is_managed: false,
  api_url: "wss://api.firezone.dev/",
  api_url_is_managed: false,
  install_updates: null,
  install_updates_is_managed: false,
  custom_auth_url: "https://app.firezone.dev/",
  custom_api_url: "wss://api.firezone.dev/",
  signed_in_with: null,
};

const customSettings: GeneralSettingsViewModel = {
  ...usSettings,
  control_plane: "Custom",
  auth_url: "https://firezone.example.com/",
  api_url: "wss://api.firezone.example.com/",
  custom_auth_url: "https://firezone.example.com/",
  custom_api_url: "wss://api.firezone.example.com/",
};

// No `act`: the user events below arrive from outside React, so the assertions retry until
// the page has caught up instead.

let container: HTMLDivElement;
let root: Root;

beforeEach(() => {
  container = document.createElement("div");
  document.body.appendChild(container);
  root = createRoot(container);
});

afterEach(() => {
  vi.useRealTimers();
  root.unmount();
  container.remove();
});

async function render(
  settings: GeneralSettingsViewModel,
  resetSettings = vi.fn()
) {
  const saveSettings = vi.fn();

  root.render(
    <GeneralSettingsPage
      settings={settings}
      saveSettings={saveSettings}
      resetSettings={resetSettings}
    />
  );
  await expect
    .element(page.getByLabelText("Control plane"))
    .toBeInTheDocument();

  return saveSettings;
}

test("picking Custom saves the last saved custom URLs", async () => {
  const saveSettings = await render({
    ...usSettings,
    custom_auth_url: "https://firezone.example.com/",
    custom_api_url: "wss://api.firezone.example.com/",
  });

  await userEvent.selectOptions(page.getByLabelText("Control plane"), "Custom");

  await vi.waitFor(() =>
    expect(saveSettings).toHaveBeenCalledWith(
      expect.objectContaining({
        control_plane: "Custom",
        auth_url: "https://firezone.example.com/",
        api_url: "wss://api.firezone.example.com/",
      })
    )
  );
});

test("leaving a valid URL saves it", async () => {
  const saveSettings = await render(customSettings);

  await userEvent.fill(
    page.getByLabelText("Auth URL"),
    "https://other.example.com/"
  );
  await userEvent.click(page.getByLabelText("Account slug"));

  await vi.waitFor(() =>
    expect(saveSettings).toHaveBeenCalledWith(
      expect.objectContaining({
        control_plane: "Custom",
        auth_url: "https://other.example.com/",
      })
    )
  );
});

test("leaving a changed account slug shows that it was saved for two seconds", async () => {
  vi.useFakeTimers();
  const saveSettings = await render(usSettings);

  await userEvent.fill(page.getByLabelText("Account slug"), "example");
  await userEvent.click(page.getByLabelText("Control plane"));
  expect(saveSettings).toHaveBeenCalledWith({ account_slug: "example" });

  root.render(
    <GeneralSettingsPage
      settings={{ ...usSettings, account_slug: "example" }}
      saveSettings={saveSettings}
      resetSettings={vi.fn()}
    />
  );
  await expect
    .element(page.getByText("Saved", { exact: true }))
    .toBeInTheDocument();

  // Polling advances fake timers too, so a short timeout keeps it from passing late.
  vi.advanceTimersByTime(2000);
  await expect
    .element(page.getByText("Saved", { exact: true }), { timeout: 100 })
    .not.toBeInTheDocument();
});

test("leaving an unchanged account slug shows nothing as saved", async () => {
  const saveSettings = await render({ ...usSettings, account_slug: "example" });

  await userEvent.fill(page.getByLabelText("Account slug"), "example");
  await userEvent.click(page.getByLabelText("Control plane"));

  expect(saveSettings).not.toHaveBeenCalled();
  await expect
    .element(page.getByText("Saved", { exact: true }))
    .not.toBeInTheDocument();
});

test("successive edits submit only the changed settings", async () => {
  const saveSettings = await render(customSettings);

  await userEvent.fill(
    page.getByLabelText("Auth URL"),
    "https://other.example.com/"
  );
  await userEvent.click(page.getByRole("switch", { name: "Start minimized" }));

  await vi.waitFor(() => expect(saveSettings).toHaveBeenCalledTimes(2));
  expect(saveSettings).toHaveBeenNthCalledWith(1, {
    control_plane: "Custom",
    auth_url: "https://other.example.com/",
  });
  expect(saveSettings).toHaveBeenNthCalledWith(2, { start_minimized: false });
});

test("leaving a local http:// auth URL saves it", async () => {
  const saveSettings = await render(customSettings);

  await userEvent.fill(
    page.getByLabelText("Auth URL"),
    "http://localhost:4000"
  );
  await userEvent.click(page.getByLabelText("Account slug"));

  await vi.waitFor(() =>
    expect(saveSettings).toHaveBeenCalledWith(
      expect.objectContaining({ auth_url: "http://localhost:4000" })
    )
  );
});

test("leaving a local ws:// API URL saves it", async () => {
  const saveSettings = await render(customSettings);

  await userEvent.fill(page.getByLabelText("API URL"), "ws://localhost:8081");
  await userEvent.click(page.getByLabelText("Account slug"));

  await vi.waitFor(() =>
    expect(saveSettings).toHaveBeenCalledWith(
      expect.objectContaining({ api_url: "ws://localhost:8081" })
    )
  );
});

test.each(["not a url", "ftp://x", "wss://api.firezone.example.com/"])(
  "leaving %s as the auth URL shows an error and saves nothing",
  async (url) => {
    const saveSettings = await render(customSettings);

    await userEvent.fill(page.getByLabelText("Auth URL"), url);
    await userEvent.click(page.getByLabelText("Account slug"));

    await expect
      .element(page.getByText("Enter a valid http:// or https:// URL"))
      .toBeInTheDocument();
    await expect
      .element(page.getByLabelText("Auth URL"))
      .toHaveAttribute("aria-invalid", "true");
    await expect.element(page.getByLabelText("Auth URL")).toHaveValue(url);
    await expect
      .element(page.getByText("Saved", { exact: true }))
      .not.toBeInTheDocument();
    expect(saveSettings).not.toHaveBeenCalled();
  }
);

test("leaving an https:// API URL shows an error and saves nothing", async () => {
  const saveSettings = await render(customSettings);

  await userEvent.fill(page.getByLabelText("API URL"), "https://x.example.com");
  await userEvent.click(page.getByLabelText("Account slug"));

  await expect
    .element(page.getByText("Enter a valid ws:// or wss:// URL"))
    .toBeInTheDocument();
  expect(saveSettings).not.toHaveBeenCalled();
});

const pendingNote =
  "Changes to account slug and control plane only take effect on the next sign-in.";

const signedIn: GeneralSettingsViewModel = {
  ...usSettings,
  account_slug: "firezone",
  signed_in_with: {
    account_slug: "firezone",
    control_plane: "CloudUs",
    auth_url: "https://app.firezone.dev/",
    api_url: "wss://api.firezone.dev/",
  },
};

test("editing the account slug while signed out shows no sign-in note", async () => {
  await render({ ...signedIn, signed_in_with: null });

  await userEvent.fill(page.getByLabelText("Account slug"), "other");

  await expect
    .element(page.getByLabelText("Account slug"))
    .toHaveValue("other");
  await expect.element(page.getByText(pendingNote)).not.toBeInTheDocument();
});

test("a draft account slug shows the sign-in note until it is reverted", async () => {
  await render(signedIn);

  await expect.element(page.getByText(pendingNote)).not.toBeInTheDocument();

  await userEvent.fill(page.getByLabelText("Account slug"), "other");
  await expect.element(page.getByText(pendingNote)).toBeInTheDocument();

  await userEvent.fill(page.getByLabelText("Account slug"), "firezone");
  await expect.element(page.getByText(pendingNote)).not.toBeInTheDocument();
});

test("a saved control plane other than the signed-in one shows the sign-in note", async () => {
  await render({ ...signedIn, control_plane: "CloudEu" });

  await expect.element(page.getByText(pendingNote)).toBeInTheDocument();
});

test("a draft custom URL shows the sign-in note", async () => {
  await render({
    ...customSettings,
    signed_in_with: {
      account_slug: "",
      control_plane: "Custom",
      auth_url: "https://firezone.example.com/",
      api_url: "wss://api.firezone.example.com/",
    },
  });

  await expect.element(page.getByText(pendingNote)).not.toBeInTheDocument();

  await userEvent.fill(
    page.getByLabelText("Auth URL"),
    "https://other.example.com"
  );
  await expect.element(page.getByText(pendingNote)).toBeInTheDocument();
});

test("Escape puts back the saved value", async () => {
  const saveSettings = await render(customSettings);

  await userEvent.fill(page.getByLabelText("Auth URL"), "not a url");
  await userEvent.keyboard("{Escape}");

  await expect
    .element(page.getByLabelText("Auth URL"))
    .toHaveValue("https://firezone.example.com/");
  expect(saveSettings).not.toHaveBeenCalled();
});

test("picking Custom without saved custom URLs shows the current ones", async () => {
  await render(usSettings);

  await userEvent.selectOptions(page.getByLabelText("Control plane"), "Custom");

  await expect
    .element(page.getByLabelText("Auth URL"))
    .toHaveValue("https://app.firezone.dev/");
  await expect
    .element(page.getByLabelText("API URL"))
    .toHaveValue("wss://api.firezone.dev/");
});

test("a cloud control plane hides the URL fields", async () => {
  await render(usSettings);

  await expect.element(page.getByLabelText("Auth URL")).not.toBeInTheDocument();
  await expect.element(page.getByLabelText("API URL")).not.toBeInTheDocument();
});

test("Reset cancels without changing the form and runs only after confirmation", async () => {
  const resetSettings = vi.fn();
  await render(usSettings, resetSettings);
  await userEvent.selectOptions(page.getByLabelText("Control plane"), "Custom");
  const trigger = page.getByRole("button", { name: "Reset to Defaults" });
  const dialog = page.getByRole("dialog", {
    name: "Reset settings to defaults?",
  });

  await userEvent.click(trigger);
  await expect.element(dialog).toBeVisible();
  await expect
    .element(page.getByRole("button", { name: "Cancel", exact: true }))
    .toHaveFocus();
  expect(resetSettings).not.toHaveBeenCalled();
  await userEvent.keyboard("{Escape}");
  await expect.element(dialog).not.toBeInTheDocument();
  await expect.element(trigger).toHaveFocus();
  await expect.element(page.getByLabelText("Auth URL")).toBeVisible();
  expect(resetSettings).not.toHaveBeenCalled();

  await userEvent.click(trigger);
  await userEvent.click(
    page.getByRole("button", { name: "Cancel", exact: true })
  );
  await expect.element(trigger).toHaveFocus();
  await expect.element(page.getByLabelText("Auth URL")).toBeVisible();
  expect(resetSettings).not.toHaveBeenCalled();

  await userEvent.click(trigger);
  await userEvent.click(
    page.getByRole("button", { name: "Reset", exact: true })
  );
  expect(resetSettings).toHaveBeenCalledTimes(1);
  await expect.element(dialog).not.toBeInTheDocument();
  await expect.element(trigger).toHaveFocus();

  await userEvent.click(trigger);
  await userEvent.dblClick(
    page.getByRole("button", { name: "Reset", exact: true })
  );
  expect(resetSettings).toHaveBeenCalledTimes(2);
  await expect.element(dialog).not.toBeInTheDocument();
});
