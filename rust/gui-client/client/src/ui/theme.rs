//! The colour tokens of the GUI, in sRGB, and the Freya theme made from them.

use freya::prelude::*;

pub(crate) struct Palette {
    pub(crate) canvas: Color,
    pub(crate) surface: Color,
    pub(crate) hover: Color,
    pub(crate) pressed: Color,
    pub(crate) overlay: Color,
    pub(crate) border: Color,
    pub(crate) border_strong: Color,
    pub(crate) border_emphasis: Color,
    pub(crate) heading: Color,
    pub(crate) body: Color,
    pub(crate) subtle: Color,
    pub(crate) muted: Color,
    pub(crate) brand: Color,
    pub(crate) brand_muted: Color,
    pub(crate) brand_hover: Color,
    pub(crate) error: Color,
    pub(crate) warning: Color,
    pub(crate) success: Color,
    pub(crate) focus: Color,
}

const fn rgba(r: u8, g: u8, b: u8, percent: u16) -> Color {
    Color::from_argb((percent * 255 / 100) as u8, r, g, b)
}

const fn rgb(r: u8, g: u8, b: u8) -> Color {
    Color::from_rgb(r, g, b)
}

pub(crate) const LIGHT: Palette = Palette {
    canvas: rgb(238, 241, 246),
    surface: rgb(255, 255, 255),
    hover: rgb(232, 236, 242),
    pressed: rgb(218, 224, 233),
    overlay: rgb(255, 255, 255),
    border: rgba(15, 23, 42, 8),
    border_strong: rgba(15, 23, 42, 16),
    border_emphasis: rgba(15, 23, 42, 28),
    heading: rgb(15, 23, 42),
    body: rgb(71, 85, 105),
    subtle: rgb(110, 129, 151),
    muted: rgb(165, 176, 186),
    brand: rgb(255, 118, 5),
    brand_muted: rgb(255, 249, 245),
    brand_hover: rgb(194, 87, 0),
    error: rgb(220, 38, 38),
    warning: rgb(217, 119, 6),
    success: rgb(22, 163, 74),
    focus: rgb(255, 118, 5),
};

pub(crate) const DARK: Palette = Palette {
    canvas: rgb(8, 12, 20),
    surface: rgb(15, 22, 35),
    hover: rgb(36, 49, 73),
    pressed: rgb(48, 63, 92),
    overlay: rgb(30, 42, 63),
    border: rgba(241, 245, 249, 7),
    border_strong: rgba(241, 245, 249, 12),
    border_emphasis: rgba(241, 245, 249, 22),
    heading: rgb(241, 245, 249),
    body: rgb(148, 163, 184),
    subtle: rgb(78, 99, 122),
    muted: rgb(45, 63, 82),
    brand: rgb(255, 154, 71),
    brand_muted: rgba(255, 118, 5, 12),
    brand_hover: rgb(255, 180, 106),
    error: rgb(248, 113, 113),
    warning: rgb(217, 119, 6),
    success: rgb(74, 222, 128),
    focus: rgb(255, 154, 71),
};

/// Freya's theme in our colours, so that its controls need no per-instance colours.
pub(crate) fn theme(preferred: PreferredTheme) -> Theme {
    let (mut theme, p) = match preferred {
        PreferredTheme::Light => (light_theme(), &LIGHT),
        PreferredTheme::Dark => (dark_theme(), &DARK),
    };

    for (role, color) in [
        (ColorRole::Primary, p.brand),
        (ColorRole::Secondary, p.brand_muted),
        (ColorRole::Tertiary, p.brand_hover),
        (ColorRole::Success, p.success),
        (ColorRole::Warning, p.warning),
        (ColorRole::Error, p.error),
        (ColorRole::Background, p.overlay),
        (ColorRole::SurfacePrimary, p.pressed),
        (ColorRole::SurfaceSecondary, p.hover),
        (ColorRole::SurfaceTertiary, p.surface),
        (ColorRole::SurfaceInverse, p.subtle),
        (ColorRole::SurfaceInverseSecondary, p.body),
        (ColorRole::SurfaceInverseTertiary, p.heading),
        (ColorRole::Border, p.border_strong),
        (ColorRole::BorderFocus, p.focus),
        (ColorRole::TextPrimary, p.heading),
        (ColorRole::TextSecondary, p.body),
        (ColorRole::TextPlaceholder, p.muted),
        (ColorRole::TextInverse, Color::WHITE),
        (ColorRole::Focus, p.focus),
    ] {
        theme.set_var(role.key(), color);
    }
    CornerRadiusScale {
        base_radius: 4.,
        ..CornerRadiusScale::default()
    }
    .apply_to(&mut theme.variables);

    theme.set_theme(
        "switch",
        SwitchColorsThemePreference {
            background: p.border_emphasis.into(),
            thumb_background: Color::WHITE.into(),
            toggled_background: p.brand.into(),
            toggled_thumb_background: Color::WHITE.into(),
            focus_border_fill: p.focus.into(),
        },
    );
    theme.set_theme(
        "switch_layout",
        SwitchLayoutThemePreference {
            margin: Gaps::new_all(0.).into(),
            width: 36.0.into(),
            height: 20.0.into(),
            padding: 2.0.into(),
            density: Preference::Reference(Density::key()),
            thumb_size: 16.0.into(),
            toggled_thumb_size: 16.0.into(),
            pressed_thumb_size_offset: 2.0.into(),
            thumb_offset: 0.0.into(),
            toggled_thumb_offset: 16.0.into(),
        },
    );
    theme.set_theme(
        "button_layout",
        ButtonLayoutThemePreference {
            font_size: Preference::Reference(TextRole::Control.key()),
            padding: Gaps::new(9., 14., 9., 14.).into(),
            margin: Gaps::new_all(0.).into(),
            corner_radius: Preference::Reference(CornerRadiusRole::Md.key()),
            width: Size::Inner.into(),
            height: Size::Inner.into(),
        },
    );
    theme.set_theme(
        "circular_loader",
        CircularLoaderThemePreference {
            primary_color: p.brand.into(),
        },
    );

    theme
}
