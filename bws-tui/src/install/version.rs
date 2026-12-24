//! Query only the manager's root peer. Older brokers close the connection.
use super::{observe::Observation, reach, Fact};
use crate::broker::{
    peercred::read_peer_credentials,
    protocol::{read_frame, write_frame, Frame, RequestFrame, ResponseFrame},
};
use anyhow::{bail, ensure, Result};
use std::{fs, os::unix::fs::MetadataExt, path::Path, time::Duration};

pub(super) struct Running {
    pub version: String,
    pub matches: bool,
    pub activity: (u64, u64),
}

pub(super) fn query(socket: &Path, pid: i32, executable: &Path) -> Result<Running> {
    let mut stream = reach::connect(socket)?;
    let peer = read_peer_credentials(&stream)?;
    ensure!(
        peer.uid == 0 && peer.pid == pid,
        "unexpected daemon identity"
    );
    stream.set_nonblocking(false)?;
    stream.set_read_timeout(Some(Duration::from_secs(1)))?;
    stream.set_write_timeout(Some(Duration::from_secs(1)))?;
    write_frame(&mut stream, &Frame::Request(RequestFrame::Version))?;
    let Frame::Response(ResponseFrame::Version {
        version,
        activity,
        device,
        inode,
    }) = read_frame(&mut stream)?
    else {
        bail!("no daemon version")
    };
    let image = fs::symlink_metadata(executable)?;
    Ok(Running {
        activity,
        version,
        matches: (image.dev(), image.ino()) == (device, inode),
    })
}

pub(super) fn report(o: &Observation) {
    println!("client version: {}", env!("CARGO_PKG_VERSION"));
    let running = match &o.service {
        Fact::Known(service) if service.active => service
            .pid
            .and_then(|pid| query(&o.layout.socket, pid, &o.layout.executable).ok()),
        _ => None,
    };
    if let Some(r) = running {
        println!("daemon version: {}", r.version);
        println!(
            "daemon matches binary: {}",
            if r.matches && r.version == env!("CARGO_PKG_VERSION") {
                "yes"
            } else {
                "no (restart required)"
            }
        );
    } else {
        println!(
            "daemon version: unknown (could not verify the managed broker version)\ndaemon matches binary: unknown"
        );
    }
}
