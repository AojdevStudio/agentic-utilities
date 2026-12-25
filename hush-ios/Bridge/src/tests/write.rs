//! Edit and delete against the mock cloud: read, compare, then one write.

use std::time::Duration;

use serde_json::{Value, json};
use wiremock::ResponseTemplate;

use super::cloud::{
    Cloud, LATER, PROJECT, SECRET, Store, delete_body, delete_request, secret_body, secret_route,
    update_request,
};
use super::code;

const DELETE_ROUTE: &str = "/api/secrets/delete";

fn unlocked(deadline: Duration) -> Cloud {
    let cloud = Cloud::start(deadline);
    cloud.login();
    cloud
}

/// The API calls after login, without the identity server.
fn api(cloud: &Cloud) -> Vec<String> {
    let mut seen = cloud.seen();
    seen.retain(|request| request.contains("/api/"));
    seen
}

fn found() -> ResponseTemplate {
    ResponseTemplate::new(200).set_body_json(secret_body())
}

#[test]
fn an_edit_without_a_value_keeps_the_stored_one() {
    let cloud = unlocked(Duration::from_secs(5));
    cloud.mount("GET", &secret_route(), found());
    cloud.mount("PUT", &secret_route(), Store);
    let envelope = cloud.call(update_request());
    let data = &envelope["data"];
    assert_eq!(data["value"], "TEST", "{envelope}");
    assert_eq!(data["key"], "NEW_KEY");
    assert_eq!(data["note"], "new note");
    assert_eq!(data["projectID"], PROJECT);
    assert!(
        data["revision"].as_str().unwrap().starts_with("2024-05-05"),
        "{LATER}"
    );
    let route = secret_route();
    assert_eq!(
        api(&cloud),
        [format!("GET {route}"), format!("PUT {route}")]
    );
}

#[test]
fn an_edit_can_replace_the_value_and_clear_the_project() {
    let cloud = unlocked(Duration::from_secs(5));
    cloud.mount("GET", &secret_route(), found());
    cloud.mount("PUT", &secret_route(), Store);
    let mut request = update_request();
    request["value"] = json!("line one\nline two\n");
    request["note"] = json!("");
    // Swift leaves the field out for "no project".
    request.as_object_mut().unwrap().remove("projectID");
    let data = cloud.call(request)["data"].clone();
    assert_eq!(data["value"], "line one\nline two\n");
    assert_eq!(data["note"], "");
    assert_eq!(data["projectID"], Value::Null);
}

#[test]
fn a_secret_changed_elsewhere_is_never_overwritten_or_deleted() {
    let cloud = unlocked(Duration::from_secs(5));
    let mut newer = secret_body();
    newer["revisionDate"] = json!(LATER);
    cloud.mount(
        "GET",
        &secret_route(),
        ResponseTemplate::new(200).set_body_json(newer),
    );
    assert_eq!(code(&cloud.call(update_request())), Some("conflict"));

    let mut renamed = delete_request();
    renamed["key"] = json!("OLD_NAME");
    let mut moved = delete_request();
    moved.as_object_mut().unwrap().remove("projectID");
    for request in [renamed, moved] {
        assert_eq!(code(&cloud.call(request)), Some("conflict"));
    }
    assert!(
        api(&cloud).iter().all(|r| r.starts_with("GET")),
        "a write was sent"
    );
}

#[test]
fn a_secret_that_is_gone_is_reported_before_any_write() {
    let cloud = unlocked(Duration::from_secs(5));
    for (status, expected) in [
        (404, "missing"),
        (403, "missing"),
        (401, "authentication"),
        (500, "network"),
    ] {
        for request in [update_request(), delete_request()] {
            cloud.reset();
            cloud.mount("GET", &secret_route(), ResponseTemplate::new(status));
            assert_eq!(
                code(&cloud.call(request)),
                Some(expected),
                "status {status}"
            );
            assert_eq!(api(&cloud).len(), 1);
        }
    }
}

#[test]
fn a_refused_write_is_read_only_and_other_refusals_stay_distinct() {
    let cloud = unlocked(Duration::from_secs(5));
    for (status, expected) in [
        (404, "read_only"),
        (403, "read_only"),
        (400, "invalid_request"),
        (401, "authentication"),
        (429, "network"),
    ] {
        for (verb, route, request) in [
            ("PUT", secret_route(), update_request()),
            ("POST", DELETE_ROUTE.to_owned(), delete_request()),
        ] {
            cloud.reset();
            cloud.mount("GET", &secret_route(), found());
            cloud.mount(verb, &route, ResponseTemplate::new(status));
            assert_eq!(
                code(&cloud.call(request)),
                Some(expected),
                "{verb} {status}"
            );
        }
    }
}

#[test]
fn an_uncertain_write_is_unknown_and_never_retried() {
    let cloud = unlocked(Duration::from_millis(500));
    for answer in [
        ResponseTemplate::new(500),
        ResponseTemplate::new(502),
        ResponseTemplate::new(408),
        ResponseTemplate::new(499),
        found().set_delay(Duration::from_secs(2)),
        ResponseTemplate::new(200).set_body_json(json!({"object": "list"})),
    ] {
        for (verb, route, request) in [
            ("PUT", secret_route(), update_request()),
            ("POST", DELETE_ROUTE.to_owned(), delete_request()),
        ] {
            cloud.reset();
            cloud.mount("GET", &secret_route(), found());
            cloud.mount(verb, &route, answer.clone());
            assert_eq!(code(&cloud.call(request)), Some("unknown_write"), "{verb}");
            let writes = api(&cloud).iter().filter(|r| !r.starts_with("GET")).count();
            assert_eq!(writes, 1);
        }
    }
}

#[test]
fn a_delete_reports_the_servers_answer_for_that_secret() {
    let cloud = unlocked(Duration::from_secs(5));
    for (body, expected) in [
        (delete_body(json!("")), None),
        (delete_body(Value::Null), None),
        (delete_body(json!("access denied")), Some("read_only")),
        (delete_body(json!("something new")), Some("unknown_write")),
        (json!({"object": "list", "data": []}), Some("unknown_write")),
    ] {
        cloud.reset();
        cloud.mount("GET", &secret_route(), found());
        cloud.mount(
            "POST",
            DELETE_ROUTE,
            ResponseTemplate::new(200).set_body_json(body),
        );
        let envelope = cloud.call(delete_request());
        assert_eq!(code(&envelope), expected, "{envelope}");
        if expected.is_none() {
            assert_eq!(envelope["data"], json!({"id": SECRET}));
        }
    }
}

/// Answers a project write with the name it received.
struct StoreProject;

impl wiremock::Respond for StoreProject {
    fn respond(&self, request: &wiremock::Request) -> ResponseTemplate {
        let sent: Value = request.body_json().expect("project body");
        ResponseTemplate::new(200).set_body_json(json!({
            "id": PROJECT, "organizationId": super::cloud::ORG, "name": sent["name"],
            "creationDate": LATER, "revisionDate": LATER, "object": "project",
        }))
    }
}

fn project_routes() -> [(&'static str, String, Value); 2] {
    let create = format!("/api/organizations/{}/projects", super::cloud::ORG);
    let new = json!({"op": "project", "name": "New project"});
    let rename = json!({"op": "project", "id": PROJECT, "name": "New name"});
    [
        ("POST", create, new),
        ("PUT", format!("/api/projects/{PROJECT}"), rename),
    ]
}

#[test]
fn a_project_is_made_and_renamed_with_one_request() {
    for (method, route, request) in project_routes() {
        let cloud = unlocked(Duration::from_secs(5));
        cloud.mount(method, &route, StoreProject);
        let name = request["name"].clone();
        let envelope = cloud.call(request);
        assert_eq!(
            envelope["data"],
            json!({"id": PROJECT, "name": name}),
            "{envelope}"
        );
        assert_eq!(api(&cloud), [format!("{method} {route}")]);
    }
}

#[test]
fn a_project_write_says_whether_it_may_have_happened() {
    let cases = [
        (400, "invalid_request"),
        (401, "authentication"),
        (404, "read_only"),
        (408, "unknown_write"),
        (500, "unknown_write"),
    ];
    for (method, route, request) in project_routes() {
        for (status, expected) in cases {
            let cloud = unlocked(Duration::from_secs(5));
            cloud.mount(method, &route, ResponseTemplate::new(status));
            assert_eq!(
                code(&cloud.call(request.clone())),
                Some(expected),
                "{method} {status}"
            );
            assert_eq!(api(&cloud).len(), 1, "never retried");
        }
    }
}

#[test]
fn a_blank_or_long_project_name_is_never_sent() {
    let cloud = unlocked(Duration::from_secs(5));
    for name in [String::new(), "  ".into(), "x".repeat(501)] {
        let request = json!({"op": "project", "name": name});
        assert_eq!(code(&cloud.call(request)), Some("invalid_request"));
    }
    assert!(api(&cloud).is_empty());
}

/// The value of the read goes back with an edit that keeps it.
#[test]
fn a_read_about_another_secret_stops_the_write() {
    let cloud = unlocked(Duration::from_secs(5));
    let mut other = secret_body();
    other["id"] = json!("00000000-0000-4000-8000-000000000001");
    cloud.mount(
        "GET",
        &secret_route(),
        ResponseTemplate::new(200).set_body_json(other),
    );
    for request in [update_request(), delete_request()] {
        assert_eq!(code(&cloud.call(request)), Some("internal"));
    }
    assert!(
        api(&cloud).iter().all(|call| call.starts_with("GET")),
        "a write was sent"
    );
}

/// The read used up the shared time, so nothing was written and nothing is unknown.
#[test]
fn a_read_that_takes_too_long_stops_the_write() {
    let cloud = unlocked(Duration::from_millis(300));
    cloud.mount(
        "GET",
        &secret_route(),
        found().set_delay(Duration::from_secs(1)),
    );
    for request in [update_request(), delete_request()] {
        assert_eq!(code(&cloud.call(request)), Some("network"));
    }
    assert!(
        api(&cloud).iter().all(|call| call.starts_with("GET")),
        "a write was sent"
    );
}
