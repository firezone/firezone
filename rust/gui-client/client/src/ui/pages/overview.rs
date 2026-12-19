use freya::prelude::*;

use crate::{
    ui::{
        Ui,
        components::{pal, text},
    },
    view::SessionViewModel,
};

#[derive(PartialEq)]
pub(crate) struct Overview(pub(crate) Option<SessionViewModel>);

impl Component for Overview {
    fn render(&self) -> impl IntoElement {
        let requests = Ui::get().requests;
        let p = pal();
        let small = |s: &'static str| {
            text(s, 12.)
                .width(Size::fill())
                .color(p.subtle)
                .text_align(TextAlign::Center)
        };
        let strong = |s: &str| {
            Span::new(s.to_owned())
                .font_weight(FontWeight::BOLD)
                .color(p.heading)
        };

        let session: Element = match &self.0 {
            None | Some(SessionViewModel::SignedOut) => column()
                .child(
                    text("You can sign in by clicking the Firezone icon in the taskbar or by clicking the button below.", 14.)
                        .width(Size::fill())
                        .text_align(TextAlign::Center),
                )
                .child(Button::new().filled().on_press(move |_| requests.sign_in()).child("Sign in"))
                .child(small("Firezone will continue running after this window is closed.\nIt is always available from the taskbar."))
                .into(),
            Some(SessionViewModel::Loading) => column()
                .child(CircularLoader::new().size(20.))
                .child(small("Firezone will continue running in the taskbar after this window is closed."))
                .into(),
            Some(SessionViewModel::SignedIn { account_slug, actor_name }) => column()
                .child(
                    paragraph()
                        .width(Size::fill())
                        .text_align(TextAlign::Center)
                        .line_height(20. / 14.)
                        .span("You are currently signed into \u{a0}")
                        .span(strong(account_slug))
                        .span("\u{a0}as\u{a0}")
                        .span(strong(actor_name))
                        .span(".\nClick the Firezone icon in the taskbar to see the list of Resources."),
                )
                .child(Button::new().filled().on_press(move |_| requests.sign_out()).child("Sign out"))
                .child(small("Firezone will continue running in the taskbar after this window is closed."))
                .into(),
        };

        rect().expanded().center().padding(24.).child(
            column()
                .max_width(Size::px(512.))
                .child(super::logo())
                .child(
                    text("Firezone", 20.)
                        .font_weight(FontWeight::SEMI_BOLD)
                        .color(p.heading)
                        .letter_spacing(-0.5),
                )
                .child(session),
        )
    }
}

fn column() -> Rect {
    rect()
        .width(Size::fill())
        .cross_align(Alignment::Center)
        .spacing(16.)
}
