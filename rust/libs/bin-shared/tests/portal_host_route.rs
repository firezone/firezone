#![cfg(windows)]
#![allow(clippy::unwrap_used)]

use bin_shared::platform::{portal_tcp_socket_factory, tcp_socket_factory};
use std::net::SocketAddr;

#[tokio::test]
#[ignore = "Needs admin and Internet"]
async fn closing_another_connection_keeps_portal_host_route() {
    let remote = SocketAddr::from(([1, 1, 1, 1], 443));

    let _portal = portal_tcp_socket_factory(remote)
        .unwrap()
        .connect(remote)
        .await
        .unwrap();
    let other = tcp_socket_factory(remote)
        .unwrap()
        .connect(remote)
        .await
        .unwrap();
    drop(other);

    assert_eq!(host_routes(remote), 1);
}

fn host_routes(remote: SocketAddr) -> usize {
    let output = std::process::Command::new("powershell")
        .args([
            "-NoProfile",
            "-Command",
            &format!(
                "(Get-NetRoute -DestinationPrefix {}/32 -ErrorAction SilentlyContinue | Measure-Object).Count",
                remote.ip()
            ),
        ])
        .output()
        .unwrap();

    String::from_utf8(output.stdout)
        .unwrap()
        .trim()
        .parse()
        .unwrap()
}
