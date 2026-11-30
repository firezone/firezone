use freya::prelude::*;

use crate::ui::{
    Build, MONO, Ui,
    components::{pal, text},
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
            .child(
                Button::new()
                    .flat()
                    .padding(0.)
                    .margin((0., 0., 24., 0.))
                    .hover_background(Color::TRANSPARENT)
                    .on_press(move |_| {
                        *logo_clicks.write() += 1;
                        if logo_clicks() == DEVELOPER_SETTINGS_UNLOCK_CLICKS {
                            requests.set_developer_settings_unlocked(true);
                        }
                    })
                    .child(super::logo().a11y_builder(|node| node.set_value("Firezone Logo"))),
            )
            .child(text("Version", 14.).margin((0., 0., 4., 0.)))
            .child(
                rect()
                    .horizontal()
                    .margin((0., 0., 24., 0.))
                    .font_size(18.)
                    .font_weight(FontWeight::BOLD)
                    .color(p.heading)
                    .child(text(format!("{} (", build.version), 18.))
                    .child(
                        link(format!(
                            "https://github.com/firezone/firezone/commit/{}",
                            build.git_sha
                        ))
                        .padding((0., 2.))
                        .child(
                            text(build.git_sha[..8].to_owned(), 18.)
                                .font_family(MONO)
                                .text_decoration(TextDecoration::Underline),
                        ),
                    )
                    .child(text(")", 18.)),
            )
            .child(
                link("https://www.firezone.dev/kb?utm_source=product".to_owned())
                    .child(text("Documentation", 14.).font_weight(FontWeight::MEDIUM)),
            ),
    )
}

fn link(url: String) -> Button {
    Button::new()
        .flat()
        .color(pal().brand)
        .on_press(move |_| Platform::get().open_url(url.clone()))
}
