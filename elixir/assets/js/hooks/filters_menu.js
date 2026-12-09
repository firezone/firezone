// Closes a LiveTable Filters menu when Escape is pressed anywhere inside it,
// and returns focus to the Filters button.
//
// The menu is opened and closed with JS commands, which LiveView keeps across
// patches, so the menu stays open while filter changes re-render the form.
// `phx-keydown` only fires for the element that has it, not its descendants,
// so it can't catch Escape from the inputs inside the menu.
//
// Expects these data attributes on the hook element:
//   data-close:  the JS command that closes the menu
//   data-menu:   the menu's id
//   data-button: the Filters button's id
export const FiltersMenu = {
  mounted() {
    this._onKeydown = (event) => {
      if (event.key !== "Escape" || event.defaultPrevented) return;

      const menu = document.getElementById(this.el.dataset.menu);
      if (!menu || menu.classList.contains("hidden")) return;

      // Keep the Escape from also closing a panel or modal behind the table.
      event.stopPropagation();
      this.liveSocket.execJS(this.el, this.el.dataset.close);
      document.getElementById(this.el.dataset.button)?.focus();
    };

    this.el.addEventListener("keydown", this._onKeydown);
  },

  destroyed() {
    this.el.removeEventListener("keydown", this._onKeydown);
  },
};
