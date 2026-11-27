#include <Arduino.h>
#include <ESPmDNS.h>
#include <Preferences.h>
#include <WebServer.h>
#include <WiFi.h>
#include <esp_camera.h>

namespace {

constexpr char kHostname[] = "esp32cam";
constexpr char kSetupSsid[] = "WalkAid-CAM-Setup";
constexpr char kSetupPassword[] = "WalkAidCam";
constexpr uint16_t kHttpPort = 80;
constexpr uint32_t kWifiConnectTimeoutMs = 20000;

WebServer server(kHttpPort);
Preferences preferences;
bool cameraReady = false;
bool mdnsReady = false;
bool pendingWifiConnect = false;

const char kSetupPage[] PROGMEM = R"HTML(
<!doctype html><html><head><meta name="viewport" content="width=device-width">
<title>WalkAid camera setup</title></head><body>
<h2>Connect WalkAid camera to a hotspot</h2>
<p>Enter the Wi-Fi network shared with the WalkAid phone, then reconnect
the phone to its usual network. The camera serves JPEG at /capture.</p>
<form method="post" action="/configure">
<label>Wi-Fi name <input name="ssid" maxlength="32" required></label><br>
<label>Password <input name="password" maxlength="63" type="password"></label><br>
<button type="submit">Save and connect</button></form></body></html>
)HTML";

bool initializeCamera() {
  camera_config_t config = {};
  config.ledc_channel = LEDC_CHANNEL_0;
  config.ledc_timer = LEDC_TIMER_0;
  config.pin_d0 = 5;
  config.pin_d1 = 18;
  config.pin_d2 = 19;
  config.pin_d3 = 21;
  config.pin_d4 = 36;
  config.pin_d5 = 39;
  config.pin_d6 = 34;
  config.pin_d7 = 35;
  config.pin_xclk = 0;
  config.pin_pclk = 22;
  config.pin_vsync = 25;
  config.pin_href = 23;
  config.pin_sccb_sda = 26;
  config.pin_sccb_scl = 27;
  config.pin_pwdn = 32;
  config.pin_reset = -1;
  config.xclk_freq_hz = 20000000;
  config.pixel_format = PIXFORMAT_JPEG;
  config.frame_size = psramFound() ? FRAMESIZE_SVGA : FRAMESIZE_VGA;
  config.jpeg_quality = 12;
  config.fb_count = psramFound() ? 2 : 1;
  config.grab_mode = CAMERA_GRAB_LATEST;
  config.fb_location = psramFound() ? CAMERA_FB_IN_PSRAM : CAMERA_FB_IN_DRAM;

  const esp_err_t result = esp_camera_init(&config);
  if (result != ESP_OK) {
    Serial.printf("Camera init failed: 0x%x\n", result);
    return false;
  }
  return true;
}

void startSetupAccessPoint() {
  WiFi.mode(WIFI_AP_STA);
  if (!WiFi.softAP(kSetupSsid, kSetupPassword)) {
    Serial.println("Could not start camera setup access point");
    return;
  }
  Serial.printf("Setup AP: %s  password: %s  URL: http://%s/\n", kSetupSsid,
                kSetupPassword, WiFi.softAPIP().toString().c_str());
}

bool connectStation(const String& ssid, const String& password) {
  if (ssid.length() == 0) {
    return false;
  }

  WiFi.mode(WIFI_STA);
  WiFi.begin(ssid.c_str(), password.c_str());
  Serial.printf("Joining hotspot %s", ssid.c_str());
  const uint32_t startedAt = millis();
  while (WiFi.status() != WL_CONNECTED &&
         millis() - startedAt < kWifiConnectTimeoutMs) {
    delay(250);
    Serial.print('.');
  }
  Serial.println();

  if (WiFi.status() != WL_CONNECTED) {
    Serial.println("Hotspot connection timed out");
    return false;
  }

  Serial.printf("Camera IP: %s\n", WiFi.localIP().toString().c_str());
  mdnsReady = MDNS.begin(kHostname);
  if (mdnsReady) {
    MDNS.addService("http", "tcp", kHttpPort);
    Serial.println("Camera mDNS name: http://esp32cam.local/");
  } else {
    Serial.println("mDNS startup failed; use the camera IP instead");
  }
  return true;
}

void handleRoot() {
  server.send(200, "text/html", FPSTR(kSetupPage));
}

void handleHealth() {
  const String body = String("{\"camera\":\"") +
                      (cameraReady ? "ready" : "error") +
                      "\",\"wifi\":\"" +
                      (WiFi.status() == WL_CONNECTED ? "connected"
                                                     : "disconnected") +
                      "\",\"capture\":\"/capture\"}";
  server.send(200, "application/json", body);
}

void handleCapture() {
  if (!cameraReady) {
    server.send(503, "text/plain", "Camera sensor is unavailable");
    return;
  }

  camera_fb_t* frame = esp_camera_fb_get();
  if (frame == nullptr) {
    server.send(503, "text/plain", "Could not capture a frame");
    return;
  }

  WiFiClient client = server.client();
  client.printf(
      "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: %u\r\n"
      "Cache-Control: no-store\r\nConnection: close\r\n"
      "Access-Control-Allow-Origin: *\r\n\r\n",
      static_cast<unsigned int>(frame->len));
  const size_t written = client.write(frame->buf, frame->len);
  if (written != frame->len) {
    Serial.printf("Short image response: %u of %u bytes\n",
                  static_cast<unsigned int>(written),
                  static_cast<unsigned int>(frame->len));
  }
  esp_camera_fb_return(frame);
  client.stop();
}

void handleConfigure() {
  const String ssid = server.arg("ssid");
  const String password = server.arg("password");
  if (ssid.length() == 0 || ssid.length() > 32 || password.length() > 63) {
    server.send(400, "text/plain", "Invalid Wi-Fi credentials");
    return;
  }

  preferences.begin("walkaid-cam", false);
  preferences.putString("ssid", ssid);
  preferences.putString("password", password);
  preferences.end();

  server.send(200, "text/html",
              "<p>Saved. The camera is connecting to the hotspot. "
              "Use http://esp32cam.local/ or its IP in WalkAid.</p>");
  pendingWifiConnect = true;
}

void startHttpServer() {
  server.on("/", HTTP_GET, handleRoot);
  server.on("/health", HTTP_GET, handleHealth);
  server.on("/capture", HTTP_GET, handleCapture);
  server.on("/configure", HTTP_POST, handleConfigure);
  server.onNotFound([]() {
    server.send(404, "text/plain", "Not found. Use /capture or /health.");
  });
  server.begin();
}

void attemptConfiguredWifi() {
  preferences.begin("walkaid-cam", true);
  const String ssid = preferences.getString("ssid", "");
  const String password = preferences.getString("password", "");
  preferences.end();

  if (!connectStation(ssid, password)) {
    startSetupAccessPoint();
  }
}

}  // namespace

void setup() {
  Serial.begin(115200);
  delay(200);

  cameraReady = initializeCamera();
  if (!cameraReady) {
    Serial.println("Camera is not available; check AI Thinker board and PSRAM");
  }

  attemptConfiguredWifi();
  startHttpServer();
}

void loop() {
  server.handleClient();
  if (pendingWifiConnect) {
    pendingWifiConnect = false;
    preferences.begin("walkaid-cam", true);
    const String ssid = preferences.getString("ssid", "");
    const String password = preferences.getString("password", "");
    preferences.end();
    WiFi.disconnect(true, true);
    if (mdnsReady) {
      MDNS.end();
    }
    mdnsReady = false;
    if (!connectStation(ssid, password)) {
      startSetupAccessPoint();
    }
  }
  delay(2);
}
