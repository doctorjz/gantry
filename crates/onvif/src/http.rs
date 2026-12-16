//! One SOAP request over plain HTTP, and what came back.

use std::time::Duration;

use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper::header::{AUTHORIZATION, CONTENT_TYPE, HOST, WWW_AUTHENTICATE};
use hyper::{Method, Request};
use hyper_util::rt::TokioIo;
use tokio::net::TcpStream;

use crate::xml::MAX_DOCUMENT;
use crate::Error;

pub const TIMEOUT: Duration = Duration::from_secs(10);

pub struct Reply {
    pub status: u16,
    /// Each `WWW-Authenticate` header the camera sent.
    pub challenges: Vec<String>,
    pub body: String,
}

/// The `Host` header for an address, with brackets around a bare IPv6 one.
fn authority(host: &str, port: u16) -> String {
    let host = if host.contains(':') && !host.starts_with('[') { format!("[{host}]") } else { host.to_owned() };
    if port == 80 {
        host
    } else {
        format!("{host}:{port}")
    }
}

pub async fn post(host: &str, port: u16, path: &str, action: &str, authorization: Option<&str>, body: String) -> Result<Reply, Error> {
    let protocol = |error: &dyn std::fmt::Display| Error::Protocol(error.to_string());
    let mut request = Request::builder()
        .method(Method::POST)
        .uri(path)
        .header(HOST, authority(host, port))
        .header(CONTENT_TYPE, format!(r#"application/soap+xml; charset=utf-8; action="{action}""#));
    if let Some(authorization) = authorization {
        request = request.header(AUTHORIZATION, authorization);
    }
    let request = request.body(Full::new(Bytes::from(body))).map_err(|error| protocol(&error))?;

    let exchange = async {
        let stream = TcpStream::connect((host.trim_start_matches('[').trim_end_matches(']'), port)).await.map_err(Error::Connect)?;
        let (mut sender, connection) =
            hyper::client::conn::http1::handshake(TokioIo::new(stream)).await.map_err(|error| protocol(&error))?;
        let driver = tokio::spawn(connection);
        let response = sender.send_request(request).await.map_err(|error| protocol(&error))?;
        let status = response.status().as_u16();
        let challenges = response
            .headers()
            .get_all(WWW_AUTHENTICATE)
            .iter()
            .filter_map(|value| value.to_str().ok().map(str::to_owned))
            .collect();
        let body = Limited::new(response.into_body(), MAX_DOCUMENT)
            .collect()
            .await
            .map_err(|error| Error::Protocol(format!("reading the answer: {error}")))?
            .to_bytes();
        driver.abort();
        Ok(Reply { status, challenges, body: String::from_utf8_lossy(&body).into_owned() })
    };
    tokio::time::timeout(TIMEOUT, exchange).await.map_err(|_| Error::Timeout(TIMEOUT.as_secs()))?
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_host_header_names_the_port_only_when_it_is_unusual() {
        assert_eq!(super::authority("192.0.2.10", 80), "192.0.2.10");
        assert_eq!(super::authority("192.0.2.10", 8000), "192.0.2.10:8000");
        assert_eq!(super::authority("2001:db8::1", 80), "[2001:db8::1]");
        assert_eq!(super::authority("[2001:db8::1]", 8080), "[2001:db8::1]:8080");
    }
}
