//! One round trip against the real Bitwarden cloud, on a secret this test makes.
//!
//! Run it by hand with a machine token that can write to a project:
//! `HUSH_LIVE_TOKEN=... cargo test live -- --ignored --nocapture`.
//! It touches nothing but the ID its own create returned, and it prints no
//! names, values, or IDs from the vault.

use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};

use super::{call, code};
use crate::ffi::{HushSession, hush_session_drop, hush_session_new};

struct Live(*mut HushSession);

impl Live {
    fn call(&self, request: Value) -> Value {
        call(self.0, request.to_string().as_bytes())
    }
}

impl Drop for Live {
    fn drop(&mut self) {
        // SAFETY: the session came from hush_session_new and is dropped once.
        unsafe { hush_session_drop(self.0) };
    }
}

#[test]
#[ignore = "needs a real machine token"]
fn a_throwaway_secret_survives_the_whole_round_trip() {
    let token = std::env::var("HUSH_LIVE_TOKEN").expect("HUSH_LIVE_TOKEN");
    let live = Live(hush_session_new(0));
    let login = live.call(json!({"op": "login", "token": token}));
    assert_eq!(code(&login), None, "login");
    let catalog = live.call(json!({"op": "catalog"}));
    let projects = catalog["data"]["projects"].as_array().expect("projects");

    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let name = format!("ZZ_HUSH_IOS_LIVE_CHECK_{stamp}");
    let (project, created) = projects
        .iter()
        .map(|project| project["id"].clone())
        .find_map(|project| {
            let made = live.call(json!({"op": "create", "key": name, "value": "placeholder\nsecond line\n", "note": "throwaway", "projectID": project}));
            match code(&made) {
                None => Some((project, made["data"].clone())),
                Some("permission") => None,
                Some(other) => panic!("create: {other}"),
            }
        })
        .expect("a project this token may write to");
    let id = created["id"].clone();
    println!("created one throwaway secret");

    let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        round_trip(&live, &id, &name, &project, &created);
    }));
    // Whatever happened above, remove it under the name it has now.
    let now = live.call(json!({"op": "read", "id": id}));
    if code(&now).is_none() {
        let key = now["data"]["key"].clone();
        let gone = live.call(json!({"op": "delete", "id": id, "key": key, "projectID": project}));
        println!("cleanup delete: {:?}", code(&gone));
    }
    if let Err(panic) = outcome {
        std::panic::resume_unwind(panic);
    }
}

fn round_trip(live: &Live, id: &Value, name: &str, project: &Value, created: &Value) {
    let read = live.call(json!({"op": "read", "id": id}))["data"].clone();
    assert!(
        read["value"] == "placeholder\nsecond line\n",
        "value after create"
    );
    assert!(
        read["revision"] == created["revision"],
        "a read and a create agree on the revision"
    );

    let first = json!({"op": "update", "id": id, "revision": read["revision"], "key": name, "note": "edited", "projectID": project});
    let noted = live.call(first.clone());
    assert_eq!(code(&noted), None, "note edit");
    let noted = noted["data"].clone();
    assert!(
        noted["value"] == read["value"],
        "a note edit kept the value"
    );
    assert!(
        noted["revision"] != read["revision"],
        "an edit changes the revision"
    );
    println!("note edited, value kept");

    assert_eq!(
        code(&live.call(first)),
        Some("conflict"),
        "an old version is refused"
    );
    println!("stale edit refused");

    let renamed = format!("{name}_RENAMED");
    let second = live.call(json!({"op": "update", "id": id, "revision": noted["revision"], "key": renamed, "value": "placeholder-2", "note": "", "projectID": project}));
    assert_eq!(code(&second), None, "an edit right after an edit");
    let read = live.call(json!({"op": "read", "id": id}))["data"].clone();
    assert!(
        read["key"] == renamed.as_str() && read["value"] == "placeholder-2" && read["note"] == "",
        "second edit"
    );
    println!("renamed, value replaced, note cleared");

    let old_name = live.call(json!({"op": "delete", "id": id, "key": name, "projectID": project}));
    assert_eq!(
        code(&old_name),
        Some("conflict"),
        "delete under the old name"
    );
    let gone = live.call(json!({"op": "delete", "id": id, "key": renamed, "projectID": project}));
    assert_eq!(code(&gone), None, "delete");
    println!("deleted");

    assert_eq!(
        code(&live.call(json!({"op": "read", "id": id}))),
        Some("permission"),
        "read after delete"
    );
    let again = live.call(json!({"op": "delete", "id": id, "key": renamed, "projectID": project}));
    assert_eq!(code(&again), Some("missing"), "second delete");
    let catalog = live.call(json!({"op": "catalog"}));
    let secrets = catalog["data"]["secrets"].as_array().expect("secrets");
    assert!(
        !secrets.iter().any(|secret| secret["id"] == *id),
        "still listed"
    );
    println!("gone from the list");
}
