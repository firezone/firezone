//! The building blocks the pages share.

use std::{borrow::Cow, time::Duration};

use freya::prelude::*;

use super::{MONO, Page, theme};

pub(crate) fn pal() -> &'static theme::Palette {
    match *Platform::get().current_window().preferred_theme.read() {
        PreferredTheme::Light => &theme::LIGHT,
        PreferredTheme::Dark => &theme::DARK,
    }
}

/// A label with the line height the design uses for its font size.
pub(crate) fn text(text: impl Into<Cow<'static, str>>, size: f32) -> Label {
    let line = match size as u32 {
        12 => 16.,
        14 => 20.,
        16 => 24.,
        _ => 28.,
    };

    label().text(text).font_size(size).line_height(line / size)
}

pub(crate) fn border(color: Color) -> Border {
    Border::new()
        .fill(color)
        .width(1.)
        .alignment(BorderAlignment::Inner)
}

pub(crate) fn border_bottom(color: Color) -> Border {
    border(color).width(BorderWidth::default().bottom(1.))
}

pub(crate) fn border_top(color: Color) -> Border {
    border(color).width(BorderWidth::default().top(1.))
}

#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Icon {
    Alert,
    Certificate,
    Check,
    Close,
    Code,
    Database,
    DeleteBin,
    Home,
    Information,
    Lock,
    Palette,
    Settings,
    ShareForward,
}

/// A Remix Icon, tinted through its `currentColor`.
pub(crate) fn icon(icon: Icon, size: f32, color: Color) -> SvgViewer {
    let svg: &'static [u8] = match icon {
        Icon::Alert => include_bytes!("../../assets/icons/alert-line.svg"),
        Icon::Certificate => include_bytes!("../../assets/icons/certificate-line.svg"),
        Icon::Check => include_bytes!("../../assets/icons/checkbox-circle-line.svg"),
        Icon::Close => include_bytes!("../../assets/icons/close-line.svg"),
        Icon::Code => include_bytes!("../../assets/icons/code-s-slash-line.svg"),
        Icon::Database => include_bytes!("../../assets/icons/database-2-line.svg"),
        Icon::DeleteBin => include_bytes!("../../assets/icons/delete-bin-line.svg"),
        Icon::Home => include_bytes!("../../assets/icons/home-line.svg"),
        Icon::Information => include_bytes!("../../assets/icons/information-line.svg"),
        Icon::Lock => include_bytes!("../../assets/icons/lock-line.svg"),
        Icon::Palette => include_bytes!("../../assets/icons/palette-line.svg"),
        Icon::Settings => include_bytes!("../../assets/icons/settings-3-line.svg"),
        Icon::ShareForward => include_bytes!("../../assets/icons/share-forward-line.svg"),
    };

    SvgViewer::new(svg)
        .width(Size::px(size))
        .height(Size::px(size))
        .color(color)
        .show_loader(false)
}

/// A borderless button showing an icon, named by `name`.
pub(crate) fn icon_button(
    with: Icon,
    name: &'static str,
    on_press: impl Into<EventHandler<Event<PressEventData>>>,
) -> Button {
    let p = pal();

    // Freya names a button by the value of its first child that has one.
    Button::new()
        .flat()
        .compact()
        .padding(8.)
        .on_press(on_press)
        .child(icon(with, 16., p.body).a11y_builder(move |node| node.set_value(name)))
}

/// A panel whose rows are divided by lines.
pub(crate) fn card(rows: impl IntoIterator<Item = Element>) -> Rect {
    let p = pal();

    rect()
        .width(Size::fill())
        .padding(1.)
        .corner_radius(4.)
        .background(p.surface)
        .border(border(p.border))
        .children(divided(rows))
}

pub(crate) fn divided(rows: impl IntoIterator<Item = Element>) -> impl Iterator<Item = Element> {
    let p = pal();

    rows.into_iter().enumerate().flat_map(move |(i, row)| {
        let divider = (i > 0).then(|| {
            rect()
                .width(Size::fill())
                .height(Size::px(1.))
                .background(p.border)
                .into_element()
        });

        divider.into_iter().chain([row])
    })
}

/// A titled card, and the notes under it.
pub(crate) fn section(
    title: &'static str,
    card: Rect,
    notes: impl IntoIterator<Item = Element>,
) -> Rect {
    let p = pal();

    rect()
        .width(Size::fill())
        .child(
            text(title, 12.)
                .font_weight(FontWeight::SEMI_BOLD)
                .color(p.body)
                .margin((0., 0., 6., 0.)),
        )
        .child(card)
        .children(notes)
}

pub(crate) fn note(with: Icon, message: &'static str) -> Element {
    let p = pal();

    rect()
        .horizontal()
        .spacing(6.)
        .padding((6., 8., 0., 8.))
        .color(p.subtle)
        .child(icon(with, 14., p.subtle).margin((1., 0., 0., 0.)))
        .child(text(message, 12.))
        .into()
}

pub(crate) fn managed_notice() -> Element {
    note(
        Icon::Lock,
        "Some settings are managed by your organization.",
    )
}

/// A labelled row with a control on its right, and what is wrong with the control's value.
///
/// A `field` control takes the width of a text field.
pub(crate) fn setting_row(
    label: &'static str,
    managed: bool,
    field: bool,
    control: impl IntoElement,
    error: Option<String>,
) -> Element {
    let p = pal();
    let title = rect()
        .horizontal()
        .cross_align(Alignment::Center)
        .spacing(6.)
        .child(
            text(label, 14.)
                .font_weight(FontWeight::MEDIUM)
                .color(p.heading),
        )
        .maybe_child(managed.then(|| icon(Icon::Lock, 14., p.subtle)));
    let control: Element = if field {
        rect()
            .width(Size::px(256.))
            .height(Size::px(36.))
            .horizontal()
            .main_align(Alignment::End)
            .cross_align(Alignment::Center)
            .child(control)
            .into()
    } else {
        control.into_element()
    };

    rect()
        .width(Size::fill())
        .padding((8., 8., 8., 16.))
        .child(
            rect()
                .width(Size::fill())
                .horizontal()
                .main_align(Alignment::SpaceBetween)
                .cross_align(Alignment::Center)
                .child(title)
                .child(control),
        )
        .maybe_child(error.map(|error| {
            rect()
                .width(Size::fill())
                .cross_align(Alignment::End)
                .child(
                    rect()
                        .width(Size::px(256.))
                        .padding((4., 0., 4., 0.))
                        .child(text(error, 12.).color(p.error)),
                )
        }))
        .into()
}

/// A labelled row with a switch, sized like the rows with a text field.
pub(crate) fn toggle(
    label: &'static str,
    checked: bool,
    managed: bool,
    on_change: impl FnMut(bool) + 'static,
) -> Element {
    setting_row(
        label,
        managed,
        true,
        switch(label, checked, managed, on_change),
        None,
    )
}

/// Freya's `Switch` takes no name, so the box around it carries the label.
pub(crate) fn switch(
    label: &'static str,
    checked: bool,
    managed: bool,
    on_change: impl FnMut(bool) + 'static,
) -> Rect {
    rect()
        .a11y_alt(label)
        .maybe(managed, |r| r.opacity(0.4))
        .child(
            Switch::new(WritableSetter::new(checked, EventHandler::new(on_change)))
                .enabled(!managed),
        )
}

/// Freya's `Select` takes no name and cannot be disabled, so the box around it carries the label
/// and a managed one only shows its value.
pub(crate) fn select(
    label: &'static str,
    options: &'static [&'static str],
    selected: usize,
    managed: bool,
    on_change: impl FnMut(usize) + 'static,
) -> Rect {
    let on_change = EventHandler::new(on_change);
    let value = text(options[selected], 14.).color(pal().heading);
    let control: Element = if managed {
        rect().padding((0., 12.)).opacity(0.4).child(value).into()
    } else {
        Select::new()
            .theme(
                SelectThemePartial::new()
                    .width(Size::fill())
                    .padding(Gaps::new(8., 12., 8., 12.)),
            )
            .list_match_width(true)
            .selected_item(value.width(Size::flex(1.)))
            .children(options.iter().enumerate().map(|(i, &option)| {
                let on_change = on_change.clone();

                MenuItem::new()
                    .selected(i == selected)
                    .on_press(move |_| on_change.call(i))
                    .child(option)
                    .into_element()
            }))
            .into()
    };

    rect().width(Size::fill()).a11y_alt(label).child(control)
}

pub(crate) fn is_url(value: &str, schemes: &[&str]) -> bool {
    url::Url::parse(value).is_ok_and(|url| {
        url.host_str().is_some_and(|h| !h.is_empty()) && schemes.contains(&url.scheme())
    })
}

/// A text field that saves on Enter and when it loses focus, and reverts on Escape.
#[derive(PartialEq)]
pub(crate) struct TextSetting {
    pub(crate) label: &'static str,
    pub(crate) value: String,
    /// What the field shows, owned by the page so that it can see drafts.
    pub(crate) text: State<String>,
    pub(crate) managed: bool,
    pub(crate) mono: bool,
    /// The URL schemes the value may have, and what to say when it has none of them.
    pub(crate) validate: Option<(&'static [&'static str], &'static str)>,
    /// Saves the value, returning why it was rejected.
    pub(crate) save: Callback<String, Option<String>>,
}

impl Component for TextSetting {
    fn render(&self) -> impl IntoElement {
        let p = pal();
        let mut text = self.text;
        // The draft a problem was found with: it shows until the field changes.
        let mut error = use_state(|| None::<(String, String)>);
        let mut last_saved = use_state(|| None::<String>);
        let mut saved = use_state(|| false);
        let value = use_reactive(&self.value);

        use_side_effect(move || {
            text.set(value.read().clone());
            error.set(None);
            if last_saved.write().take().is_some() {
                saved.set(true);
                spawn(async move {
                    timer(Duration::from_secs(2)).await;
                    saved.set(false);
                });
            }
        });

        let (validate, save) = (self.validate, self.save.clone());
        let commit = move |draft: String| {
            if draft == *value.peek() || Some(&draft) == last_saved.peek().as_ref() {
                return;
            }
            if let Some((_, problem)) = validate.filter(|(schemes, _)| !is_url(&draft, schemes)) {
                error.set(Some((draft, problem.to_owned())));
                return;
            }

            last_saved.set(Some(draft.clone()));
            if let Some(rejection) = save.call(draft.clone()) {
                last_saved.set(None);
                error.set(Some((draft, rejection)));
            }
        };

        // Freya's `Input` has no blur event, so a focus change that leaves the field saves it.
        let a11y_id = use_a11y();
        let focus = use_focus(a11y_id);
        let mut was_focused = use_state(|| false);
        let mut commit_on_blur = commit.clone();
        use_side_effect(move || {
            let focused = focus() != Focus::Not;
            if *was_focused.peek() && !focused {
                commit_on_blur(text.peek().clone());
            }
            was_focused.set_if_modified(focused);
        });

        #[expect(
            clippy::wildcard_enum_match_arm,
            reason = "Every other key edits the text"
        )]
        let on_pre_key_down = move |e: Event<KeyboardEventData>| match &e.key {
            Key::Named(NamedKey::Escape) => {
                text.set(value.peek().clone());
                error.set(None);
                true
            }
            Key::Named(NamedKey::Enter | NamedKey::Shift) => true,
            Key::Named(NamedKey::Tab) => false,
            _ => {
                e.stop_propagation();
                e.prevent_default();
                true
            }
        };

        let current = text.read().clone();
        let problem = error
            .read()
            .as_ref()
            .filter(|(draft, _)| *draft == current)
            .map(|(_, problem)| problem.clone());
        let is_draft = current != *value.read();
        let marker: Element = if is_draft {
            rect()
                .width(Size::px(8.))
                .height(Size::px(8.))
                .corner_radius(4.)
                .background(p.brand)
                .into()
        } else if saved() {
            icon(Icon::Check, 16., p.success).into()
        } else {
            rect().into()
        };
        let input = Input::new(text)
            .a11y_id(a11y_id)
            .width(Size::fill())
            .height(Size::px(36.))
            .enabled(!self.managed)
            .on_submit(commit)
            .on_pre_key_down(on_pre_key_down)
            .theme_layout(
                InputLayoutThemePartial::new()
                    .corner_radius(4.)
                    .padding((8., 0., 8., 12.)),
            )
            .theme_colors(match (problem.is_some(), self.managed) {
                (true, _) => InputColorsThemePartial::new()
                    .border_fill(p.error)
                    .focus_border_fill(p.error),
                (false, true) => InputColorsThemePartial::new().background(Color::TRANSPARENT),
                (false, false) => InputColorsThemePartial::new(),
            })
            .trailing(
                rect()
                    .width(Size::px(16.))
                    .height(Size::px(16.))
                    .margin((0., 12., 0., 8.))
                    .center()
                    .child(marker),
            );
        // Freya's `Input` names itself by its value, so the group around it carries the label.
        // It also stays focused when a press elsewhere is handled, so the group unfocuses it.
        let mut area = use_state(Area::default);
        let input = rect()
            .width(Size::fill())
            .a11y_role(AccessibilityRole::Group)
            .a11y_alt(self.label)
            .on_sized(move |e: Event<SizedEventData>| area.set_if_modified(e.area))
            .on_capture_global_pointer_up(move |e: Event<PointerEventData>| {
                if a11y_id.is_focused() && !area.read().contains(e.global_location().to_f32()) {
                    a11y_id.request_unfocus();
                }
            })
            .maybe(self.mono, |r| r.font_family(MONO).font_size(12.))
            .maybe(self.managed, |r| r.opacity(0.4))
            .child(input);

        setting_row(self.label, self.managed, true, input, problem)
    }
}

/// A modal question over a dimmed window, which Escape cancels.
pub(crate) fn confirmation_dialog(
    question: &'static str,
    confirm_label: &'static str,
    on_cancel: impl FnMut() + Clone + 'static,
    mut on_confirm: impl FnMut() + 'static,
) -> Rect {
    let p = pal();
    let shadow =
        |y, blur, spread| Shadow::from((0., y, blur, spread, Color::from_argb(26, 0, 0, 0)));
    let mut cancel = on_cancel.clone();
    let mut escape = on_cancel;

    rect()
        .position(Position::new_global())
        .layer(Layer::Overlay)
        .width(Size::window_percent(100.))
        .height(Size::window_percent(100.))
        .background(Color::from_argb(102, 0, 0, 0))
        .center()
        .on_global_key_down(move |e: Event<KeyboardEventData>| {
            if e.key == Key::Named(NamedKey::Escape) {
                escape();
            }
        })
        .child(
            rect()
                .width(Size::px(384.))
                .padding(20.)
                .corner_radius(8.)
                .background(p.overlay)
                .border(border(p.border_strong))
                .shadow(shadow(20., 25., -5.))
                .shadow(shadow(8., 10., -6.))
                .color(p.heading)
                .a11y_role(AccessibilityRole::Dialog)
                .a11y_alt(question)
                .child(text(question, 16.).font_weight(FontWeight::SEMI_BOLD))
                .child(
                    rect()
                        .width(Size::fill())
                        .margin((20., 0., 0., 0.))
                        .horizontal()
                        .main_align(Alignment::End)
                        .spacing(8.)
                        .child(Button::new().on_press(move |_| cancel()).child("Cancel"))
                        .child(
                            Button::new()
                                .theme_colors(
                                    ButtonColorsThemePartial::new()
                                        .background(p.overlay)
                                        .hover_background(p.error.with_a(26))
                                        .border_fill(p.error.with_a(102))
                                        .focus_border_fill(p.error)
                                        .color(p.error),
                                )
                                .on_press(move |_| on_confirm())
                                .child(confirm_label),
                        ),
                ),
        )
}

pub(crate) fn sidebar(
    mut page: State<Page>,
    current: Page,
    device_trust: bool,
    developer: bool,
) -> impl IntoElement {
    let p = pal();
    let item = |with: Icon, label: &'static str, target: Page| {
        let active = current == target;
        let color = if active { p.brand } else { p.body };

        // The label is a direct child so that Freya names the item by it.
        SideBarItem::new()
            .maybe(active, |item| {
                item.theme(
                    SideBarItemThemePartial::new()
                        .background(p.brand_muted)
                        .hover_background(p.brand_muted)
                        .color(p.brand),
                )
            })
            .on_press(move |_| page.set(target))
            .child(icon(with, 16., color).position(Position::new_absolute().top(2.)))
            .child(
                text(label, 14.)
                    .margin((0., 0., 0., 26.))
                    .font_weight(if active {
                        FontWeight::MEDIUM
                    } else {
                        FontWeight::NORMAL
                    }),
            )
    };

    rect()
        .width(Size::px(224.))
        .height(Size::fill())
        .padding((12., 9., 12., 8.))
        .spacing(2.)
        .background(p.surface)
        .border(border(p.border).width(BorderWidth::default().right(1.)))
        .child(item(Icon::Home, "Overview", Page::Overview))
        .child(item(Icon::Settings, "Settings", Page::Settings))
        .maybe_child(
            device_trust.then(|| item(Icon::Certificate, "Device Trust", Page::DeviceTrust)),
        )
        .child(item(Icon::Database, "Diagnostics", Page::Diagnostics))
        .child(item(Icon::Information, "About", Page::About))
        .maybe_child(developer.then(|| item(Icon::Code, "Developer", Page::Developer)))
        .maybe_child(cfg!(debug_assertions).then(|| {
            rect()
                .width(Size::fill())
                .margin((10., 0., 0., 0.))
                .padding((13., 0., 0., 0.))
                .border(border_top(p.border))
                .child(item(Icon::Palette, "Color Palette", Page::ColorPalette))
        }))
}

/// A page that scrolls.
pub(crate) fn scroll_page(content: Element) -> ScrollView {
    ScrollView::new()
        .width(Size::fill())
        .height(Size::fill())
        .child(rect().width(Size::fill()).padding(20.).child(content))
}
