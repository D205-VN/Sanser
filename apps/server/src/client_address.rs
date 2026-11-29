//! The address a request came from, for per-address rate limits.
//!
//! Behind a hosting proxy (Render) every request arrives from the proxy, so
//! the TCP peer alone would put all users under one limit. The proxy appends
//! the address it saw to `X-Forwarded-For`; with `TRUSTED_PROXY_HOPS=n` the
//! entry `n` places from the right is used. Anything further left was sent by
//! the client itself and can be made up, so it is never read.

use std::net::{IpAddr, SocketAddr};

use axum::http::{HeaderMap, header::HeaderName};

static FORWARDED_FOR: HeaderName = HeaderName::from_static("x-forwarded-for");

/// The client address as a rate-limit key.
pub fn client_ip(headers: &HeaderMap, peer: Option<SocketAddr>, hops: u8) -> String {
    let Some(peer) = peer.map(|address| address.ip()) else {
        return "local".to_owned();
    };
    // A public peer is the client itself: whatever header it sends is its own.
    if hops == 0 || !internal(peer) {
        return peer.to_string();
    }
    let entries: Vec<&str> = headers
        .get_all(&FORWARDED_FOR)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(','))
        .map(str::trim)
        .collect();
    entries
        .len()
        .checked_sub(usize::from(hops))
        .and_then(|index| entries.get(index))
        .and_then(|entry| parse(entry))
        .map_or_else(|| peer.to_string(), |address| address.to_string())
}

/// `1.2.3.4`, `1.2.3.4:5678`, `::1` or `[::1]:5678`.
fn parse(entry: &str) -> Option<IpAddr> {
    if let Ok(address) = entry.parse::<IpAddr>() {
        return Some(address);
    }
    entry.parse::<SocketAddr>().ok().map(|address| address.ip())
}

/// Loopback or a private network: where a hosting proxy connects from.
fn internal(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(v4) => {
            let [a, b, ..] = v4.octets();
            v4.is_loopback() || v4.is_private() || (a == 100 && (64..128).contains(&b))
        }
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return internal(IpAddr::V4(v4));
            }
            let first = v6.segments()[0];
            v6.is_loopback() || (first & 0xfe00) == 0xfc00 || (first & 0xffc0) == 0xfe80
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;

    fn headers(values: &[&str]) -> HeaderMap {
        let mut map = HeaderMap::new();
        for value in values {
            map.append(
                &FORWARDED_FOR,
                HeaderValue::from_str(value).expect("header"),
            );
        }
        map
    }

    fn peer(address: &str) -> Option<SocketAddr> {
        Some(SocketAddr::new(address.parse().expect("ip"), 443))
    }

    #[test]
    fn behind_one_proxy_the_entry_it_added_is_used_and_a_made_up_one_is_not() {
        let spoofed = headers(&["6.6.6.6, 203.0.113.7"]);
        assert_eq!(client_ip(&spoofed, peer("10.0.0.5"), 1), "203.0.113.7");
        assert_eq!(client_ip(&spoofed, peer("10.0.0.5"), 2), "6.6.6.6");
    }

    #[test]
    fn without_trusted_hops_the_peer_is_used() {
        let sent = headers(&["203.0.113.7"]);
        assert_eq!(client_ip(&sent, peer("10.0.0.5"), 0), "10.0.0.5");
        assert_eq!(client_ip(&HeaderMap::new(), None, 1), "local");
    }

    #[test]
    fn a_public_peer_cannot_choose_its_address() {
        let sent = headers(&["198.51.100.1"]);
        assert_eq!(client_ip(&sent, peer("203.0.113.9"), 1), "203.0.113.9");
        assert_eq!(client_ip(&sent, peer("2001:db8::1"), 1), "2001:db8::1");
    }

    #[test]
    fn a_missing_or_broken_entry_falls_back_to_the_peer() {
        assert_eq!(
            client_ip(&HeaderMap::new(), peer("10.0.0.5"), 1),
            "10.0.0.5"
        );
        assert_eq!(
            client_ip(&headers(&["unknown"]), peer("10.0.0.5"), 1),
            "10.0.0.5"
        );
        assert_eq!(
            client_ip(&headers(&["203.0.113.7"]), peer("10.0.0.5"), 2),
            "10.0.0.5"
        );
    }

    #[test]
    fn header_lines_join_and_ports_and_brackets_are_dropped() {
        let lines = headers(&["6.6.6.6", "203.0.113.7:51000"]);
        assert_eq!(client_ip(&lines, peer("127.0.0.1"), 1), "203.0.113.7");
        let v6 = headers(&["[2001:db8::7]:443"]);
        assert_eq!(client_ip(&v6, peer("fd00::1"), 1), "2001:db8::7");
    }

    #[test]
    fn internal_ranges() {
        for address in [
            "10.1.2.3",
            "172.16.0.1",
            "192.168.1.1",
            "100.64.0.1",
            "127.0.0.1",
            "::1",
            "fc00::1",
            "fe80::1",
            "::ffff:10.0.0.1",
        ] {
            assert!(internal(address.parse().expect("ip")), "{address}");
        }
        for address in ["8.8.8.8", "100.128.0.1", "172.32.0.1", "2001:db8::1"] {
            assert!(!internal(address.parse().expect("ip")), "{address}");
        }
    }
}
