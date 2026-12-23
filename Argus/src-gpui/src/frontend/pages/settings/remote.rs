// Modified version of Argus (https://github.com/Ray-lea/Argus), added 2026-12-24.
// SPDX-License-Identifier: AGPL-3.0-or-later
//! Remote access (iOS / Tailscale) settings cards and pairing QR code.
use super::super::section_rail::SectionCard;
use super::*;
use crate::frontend::widgets::ButtonExt;
use qrcode::{Color, QrCode};

impl Desktop {
    pub(super) fn remote_cards(
        &mut self,
        cards: &mut Vec<SectionCard>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let p = self.nav.palette;
        let status = crate::remote::status();

        let toggle = self.toggle(
            "remoteAccess",
            "Remote Access (Tailscale / iOS)".to_owned(),
            status.enabled,
            false,
            |_this, on, _window, cx| {
                crate::remote::set_enabled(on);
                cx.notify();
            },
            window,
            cx,
        );

        let refresh_btn = self
            .btn(
                "remote-refresh",
                "Refresh".to_owned(),
                Some("UpdateIcon"),
                Tone::Plain,
            )
            .on_click(cx.listener(|_this, _, _, cx| {
                crate::remote::refresh();
                cx.notify();
            }));

        let bind_toggle = self.toggle(
            "remoteBindAll",
            "Allow LAN & all interfaces (0.0.0.0)".to_owned(),
            status.bind_all,
            false,
            |_this, on, _window, cx| {
                crate::remote::set_bind_all(on);
                cx.notify();
            },
            window,
            cx,
        );

        let desc_text = if status.bind_all {
            "Listens on all interfaces (0.0.0.0) with token auth, surviving Tailscale restarts & LAN access."
        } else {
            "Binds only to your Tailscale IP (100.64.0.0/10) with token auth."
        };

        cards.push(SectionCard::new(
            self.setting(
                "remoteAccess",
                self.glyph("GlobeIcon"),
                "Remote Access (iOS / Tailscale)",
                Some(
                    div()
                        .flex()
                        .flex_col()
                        .child("Expose Argus telemetry and actions over Tailscale for the iOS app.")
                        .child(div().text_color(p.faint).child(desc_text))
                        .into_any_element(),
                ),
                status.error.clone().map(IntoElement::into_any_element),
                vec![refresh_btn.into_any_element(), toggle],
            ),
            [
                "Remote Access".to_owned(),
                "Tailscale".to_owned(),
                "iOS".to_owned(),
            ],
        ));

        cards.push(SectionCard::new(
            self.setting(
                "remoteBindAll",
                self.glyph("ShieldIcon"),
                "Allow LAN & All Interfaces (0.0.0.0)",
                Some(
                    div()
                        .text_color(p.faint)
                        .child("Recommended: starts immediately on boot even before Tailscale connects, and allows LAN Wi-Fi fallback.")
                        .into_any_element(),
                ),
                None,
                vec![bind_toggle],
            ),
            ["Bind All".to_owned(), "LAN".to_owned(), "0.0.0.0".to_owned()],
        ));

        let (state_text, tone) = if !status.enabled {
            ("Disabled", "off")
        } else if status.running {
            ("Listening", "ok")
        } else if status.error.is_some() {
            ("Error", "warn")
        } else {
            ("Starting", "busy")
        };

        let detail = if status.bind_all {
            let ts = status.tailscale_ip.as_deref().unwrap_or("No Tailscale");
            let lan = status.lan_ip.as_deref().unwrap_or("No LAN");
            format!(
                "0.0.0.0:{} (TS: {ts}, LAN: {lan})  |  Clients: {}",
                status.port, status.connected_clients
            )
        } else if let Some(ip) = &status.tailscale_ip {
            format!(
                "{ip}:{}  |  Connected clients: {}",
                status.port, status.connected_clients
            )
        } else {
            "Tailscale IP not detected (ensure Tailscale is connected)".to_owned()
        };

        cards.push(SectionCard::new(
            self.setting(
                "remoteStatus",
                self.glyph("PulseIcon"),
                "Server Status",
                Some(div().child(detail.clone()).into_any_element()),
                None,
                vec![self.state_pill(state_text.to_owned(), tone)],
            ),
            ["Server Status".to_owned(), detail],
        ));

        let payload = status.pairing_payload();
        let copy_btn = self
            .btn(
                "remote-copy-json",
                "Copy Pairing JSON".to_owned(),
                Some("CopyIcon"),
                Tone::Plain,
            )
            .inert(payload.is_none())
            .on_click(cx.listener(move |this, _, _, cx| {
                if let Some(ref text) = payload {
                    this.copy_text(text.clone(), "Pairing JSON".to_owned(), cx);
                    cx.notify();
                }
            }));

        let token_copy = status.token.clone();
        let copy_token_btn = self
            .btn(
                "remote-copy-token",
                "Copy Token".to_owned(),
                Some("CopyIcon"),
                Tone::Plain,
            )
            .inert(token_copy.is_empty())
            .on_click(cx.listener(move |this, _, _, cx| {
                this.copy_text(token_copy.clone(), "Remote Token".to_owned(), cx);
                cx.notify();
            }));

        let regen_btn = self
            .btn(
                "remote-regen-token",
                "Regenerate Token".to_owned(),
                None,
                Tone::Plain,
            )
            .on_click(cx.listener(|_this, _, _, cx| {
                crate::remote::regenerate_token();
                cx.notify();
            }));

        let qr_body = self.remote_pairing_body(&status);

        cards.push(SectionCard::new(
            self.setting_card(
                "remotePairing",
                self.glyph("ShieldIcon"),
                "Pairing & QR Code",
                Some(
                    div()
                        .child("Scan this QR code from the Argus iOS app, or copy the IP and token.")
                        .into_any_element(),
                ),
                None,
                vec![
                    regen_btn.into_any_element(),
                    copy_token_btn.into_any_element(),
                    copy_btn.into_any_element(),
                ],
                Some(qr_body),
            ),
            [
                "Pairing".to_owned(),
                "QR Code".to_owned(),
                "Token".to_owned(),
            ],
        ));
    }

    fn remote_pairing_body(&self, status: &crate::remote::RemoteStatus) -> AnyElement {
        let p = self.nav.palette;
        let ip_text = status
            .tailscale_ip
            .as_deref()
            .or_else(|| if status.bind_all { status.lan_ip.as_deref() } else { None })
            .unwrap_or("Not detected");
        let masked_token = if status.token.len() > 8 {
            format!(
                "{}...{}",
                &status.token[..4],
                &status.token[status.token.len() - 4..]
            )
        } else {
            status.token.clone()
        };

        let info_box = div()
            .flex()
            .flex_col()
            .gap(px(6.))
            .px(px(12.))
            .py(px(10.))
            .border_1()
            .border_color(p.stroke)
            .rounded(px(6.))
            .bg(p.layer_strong)
            .font_family(theme::mono_font())
            .text_size(theme::font(12.))
            .text_color(p.ink)
            .child(format!("Host : {ip_text}"))
            .child(format!("Port : {}", status.port))
            .child(format!("Token: {masked_token}"));

        let qr_view = status
            .pairing_payload()
            .and_then(|payload| QrCode::new(payload.as_bytes()).ok())
            .map(|code| {
                let width = code.width();
                let colors = code.to_colors();
                let cell = 4.0f32;
                let mut rows = Vec::with_capacity(width);
                for y in 0..width {
                    let mut row = div().flex().flex_row();
                    for x in 0..width {
                        let dark = colors[y * width + x] == Color::Dark;
                        row = row.child(
                            div()
                                .w(px(cell))
                                .h(px(cell))
                                .bg(if dark {
                                    gpui_kit::gpui::rgb(0x111214)
                                } else {
                                    gpui_kit::gpui::rgb(0xffffff)
                                }),
                        );
                    }
                    rows.push(row);
                }
                div()
                    .p(px(10.))
                    .rounded(px(8.))
                    .bg(gpui_kit::gpui::rgb(0xffffff))
                    .flex()
                    .flex_col()
                    .children(rows)
                    .into_any_element()
            })
            .unwrap_or_else(|| {
                div()
                    .px(px(12.))
                    .py(px(10.))
                    .border_1()
                    .border_color(p.stroke)
                    .rounded(px(6.))
                    .text_color(p.faint)
                    .child("QR code will appear once Tailscale IP is available.")
                    .into_any_element()
            });

        div()
            .flex()
            .flex_row()
            .flex_wrap()
            .items_start()
            .gap(px(14.))
            .child(qr_view)
            .child(info_box)
            .into_any_element()
    }
}
