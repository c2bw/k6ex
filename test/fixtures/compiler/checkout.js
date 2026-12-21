import http from "k6/http";
import { check, sleep } from "k6";

export const options = {
  "scenarios": {"default": {"executor": "ramping-vus", "stages": [{"duration": "1s", "target": 2}, {"duration": "250ms", "target": 0}], "startVUs": 0}},
  "thresholds": {"checks": ["rate==1"], "http_req_duration": ["p(95)<500", "max<1000"]}
};

const baseURLPattern = new RegExp("^https?://(?:[A-Za-z0-9._-]+|\\[[0-9A-Fa-f:.]+\\])(?::([0-9]+))?(?:/[^\\s\\\\?#]*)?$", "i");
const baseURLValue = __ENV.BASE_URL;
if (!baseURLValue) {
  throw new Error("Set BASE_URL to an HTTP(S) URL before running this script.");
}
const baseURLMatch = baseURLPattern.exec(baseURLValue);
if (!baseURLMatch || /[\x00-\x20\x7f]|%(?![0-9a-f]{2})/i.test(baseURLValue) ||
    (baseURLMatch[1] && (Number(baseURLMatch[1]) < 1 || Number(baseURLMatch[1]) > 65535))) {
  throw new Error("BASE_URL must be an HTTP(S) URL with a host and optional path prefix.");
}
const baseURL = baseURLValue.replace(/\/+$/, "");

function requiredEnv(name) {
  if (!Object.prototype.hasOwnProperty.call(__ENV, name)) {
    throw new Error("Set the required environment variable " + name + ".");
  }
  const value = __ENV[name];
  if (/[\x00-\x08\x0a-\x1f\x7f]/.test(value)) {
    throw new Error("Invalid characters in environment variable " + name + ".");
  }
  return value;
}
const env0 = requiredEnv("TOKEN");

export default function () {
  const response0 = http.get(baseURL + "/products", { headers: {["authorization"]: env0, ["user-agent"]: ""}, tags: {"name": "duplicate", "pool": "local"} });
  check(response0, { ["á\"`\n${ignored}\u2028"]: (response) => response.status === 200 });
  check(response0, { [""]: (response) => response.status === 200 });
  sleep(0.25);
  const response4 = http.post(baseURL + "/checkout", "{\"a\":\"á\\\"`\\n${ignored}\u2028\",\"z\":[{\"value\":1},null]}", { headers: {["authorization"]: env0, ["content-type"]: "application/json", ["user-agent"]: "k6ex"}, tags: {"name": "duplicate", "pool": "local"} });
  check(response4, { ["created"]: (response) => response.status === 201 });
}
