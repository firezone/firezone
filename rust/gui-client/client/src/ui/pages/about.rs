use freya::prelude::*;

use crate::ui::{
    Build, MONO, Ui,
    components::{Pressable, pal, text},
};

const DEVELOPER_SETTINGS_UNLOCK_CLICKS: u32 = 7;

#[derive(PartialEq)]
pub(crate) struct About(pub(crate) Build);

impl Component for About {
    fn render(&self) -> impl IntoElement {
        about(self.0)
    }
}

fn about(build: Build) -> impl IntoElement {
    let requests = Ui::get().requests;
    let mut logo_clicks = use_state(|| 0);
    let p = pal();

    rect().expanded().center().padding(24.).child(
        rect()
            .cross_align(Alignment::Center)
            .child(Pressable::new(
                |_| {
                    rect()
                        .margin((0., 0., 24., 0.))
                        .a11y_role(AccessibilityRole::Button)
                        .a11y_alt("Firezone Logo")
                        .child(super::logo())
                },
                move |_| {
                    *logo_clicks.write() += 1;
                    if logo_clicks() == DEVELOPER_SETTINGS_UNLOCK_CLICKS {
                        requests.set_developer_settings_unlocked(true);
                    }
                },
            ))
            .child(text("Version", 14.).margin((0., 0., 4., 0.)))
            .child(
                rect()
                    .horizontal()
                    .margin((0., 0., 24., 0.))
                    .font_size(18.)
                    .font_weight(FontWeight::BOLD)
                    .color(p.heading)
                    .child(text(format!("{} (", build.version), 18.))
                    .child(link(
                        format!(
                            "https://github.com/firezone/firezone/commit/{}",
                            build.git_sha
                        ),
                        move |hovered| {
                            rect().child(
                                text(build.git_sha[..8].to_owned(), 18.)
                                    .font_family(MONO)
                                    .text_decoration(TextDecoration::Underline)
                                    .color(if hovered { p.brand_hover } else { p.brand }),
                            )
                        },
                    ))
                    .child(text(")", 18.)),
            )
            .child(link(
                "https://www.firezone.dev/kb?utm_source=product".to_owned(),
                move |hovered| {
                    rect()
                        .padding((6., 8.))
                        .corner_radius(4.)
                        .maybe(hovered, |r| r.background(p.brand_muted))
                        .child(
                            text("Documentation", 14.)
                                .font_weight(FontWeight::MEDIUM)
                                .color(if hovered { p.brand_hover } else { p.brand }),
                        )
                },
            )),
    )
}

fn link(url: String, mut look: impl FnMut(bool) -> Rect + 'static) -> Pressable {
    Pressable::new(
        move |hovered| look(hovered).a11y_role(AccessibilityRole::Link),
        move |_| {
            if let Err(e) = open::that_detached(&url) {
                tracing::warn!("Failed to open {url}: {e}");
            }
        },
    )
}
