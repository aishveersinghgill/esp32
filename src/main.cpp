#include <Arduino.h>
#include <BLE2902.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BluetoothA2DPSink.h>
#include <math.h>
#include <stdlib.h>
#include <string>

namespace {

constexpr char kSpeakerName[] = "WalkAid-Speaker";
constexpr char kBleName[] = "WalkAid-Sensor";
constexpr char kServiceUuid[] = "4d4f0001-8f52-4f3d-b8a1-6a273e219101";
constexpr char kSensorUuid[] = "4d4f0002-8f52-4f3d-b8a1-6a273e219101";
constexpr char kVolumeUuid[] = "4d4f0003-8f52-4f3d-b8a1-6a273e219101";

constexpr uint8_t kLeftDacPin = 25;
constexpr uint8_t kRightDacPin = 26;
constexpr uint8_t kTriggerPins[] = {18, 19, 21};
constexpr uint8_t kEchoPins[] = {34, 35, 36};
constexpr size_t kSensorCount = 3;
constexpr uint32_t kSensorUpdateMs = 180;
constexpr float kDangerCm = 50.0f;
constexpr float kWarningCm = 150.0f;
constexpr float kSoftwareVolumeCap = 0.60f;
constexpr float kDefaultVolume = 0.35f;
constexpr uint32_t kFramesPerChunk = 128;
constexpr uint32_t kChunkQueueDepth = 8;
constexpr uint16_t kDefaultSampleRate = 44100;

struct AudioChunk {
  uint16_t frameCount;
  int16_t samples[kFramesPerChunk * 2];
};

struct Distances {
  float left;
  float right;
  float down;
};

BluetoothA2DPSink a2dpSink;
QueueHandle_t audioQueue = nullptr;
BLECharacteristic* sensorCharacteristic = nullptr;
portMUX_TYPE sensorMux = portMUX_INITIALIZER_UNLOCKED;
Distances currentDistances = {-1.0f, -1.0f, -1.0f};
volatile float masterVolume = kDefaultVolume;
volatile uint16_t outputSampleRate = kDefaultSampleRate;
volatile uint32_t droppedAudioChunks = 0;
uint32_t lastSensorUpdateMs = 0;
uint32_t callbackFrameCounter = 0;
uint32_t fallbackFrameCounter = 0;

bool validDistance(float cm) {
  return cm > 0.0f && cm <= 400.0f;
}

float readDistanceCm(size_t sensorIndex) {
  digitalWrite(kTriggerPins[sensorIndex], LOW);
  delayMicroseconds(3);
  digitalWrite(kTriggerPins[sensorIndex], HIGH);
  delayMicroseconds(10);
  digitalWrite(kTriggerPins[sensorIndex], LOW);

  const unsigned long duration =
      pulseIn(kEchoPins[sensorIndex], HIGH, 22000UL);
  if (duration == 0) {
    return -1.0f;
  }
  return static_cast<float>(duration) * 0.0343f * 0.5f;
}

Distances snapshotDistances() {
  Distances distances;
  portENTER_CRITICAL(&sensorMux);
  distances = currentDistances;
  portEXIT_CRITICAL(&sensorMux);
  return distances;
}

const char* sensorState(const Distances& distances) {
  float nearest = 401.0f;
  const float values[] = {distances.left, distances.right, distances.down};
  for (float value : values) {
    if (validDistance(value) && value < nearest) {
      nearest = value;
    }
  }
  if (nearest <= kDangerCm) {
    return "danger";
  }
  if (nearest <= kWarningCm) {
    return "warning";
  }
  return "clear";
}

void updateSensorsAndNotify() {
  const float left = readDistanceCm(0);
  const float right = readDistanceCm(1);
  const float down = readDistanceCm(2);
  const Distances distances = {left, right, down};

  portENTER_CRITICAL(&sensorMux);
  currentDistances = distances;
  portEXIT_CRITICAL(&sensorMux);

  if (sensorCharacteristic == nullptr) {
    return;
  }

  char payload[128];
  const int written = snprintf(
      payload, sizeof(payload),
      "{\"left\":%.1f,\"right\":%.1f,\"down\":%.1f,\"state\":\"%s\"}",
      left, right, down, sensorState(distances));
  if (written <= 0 || static_cast<size_t>(written) >= sizeof(payload)) {
    Serial.println("Sensor JSON serialization failed");
    return;
  }
  sensorCharacteristic->setValue(
      reinterpret_cast<uint8_t*>(payload), static_cast<size_t>(written));
  sensorCharacteristic->notify();
}

uint32_t beepPeriodSamples(float cm, uint16_t sampleRate) {
  if (!validDistance(cm) || cm > kWarningCm) {
    return 0;
  }
  const float clamped = constrain(cm, 20.0f, kWarningCm);
  const float intervalMs = 120.0f + (clamped - 20.0f) * (880.0f / 130.0f);
  return static_cast<uint32_t>(intervalMs * sampleRate / 1000.0f);
}

bool beepIsActive(uint32_t frame, float cm, uint16_t sampleRate) {
  const uint32_t period = beepPeriodSamples(cm, sampleRate);
  if (period == 0) {
    return false;
  }
  const uint32_t toneLength =
      static_cast<uint32_t>(sampleRate * 0.065f);
  return frame % period < toneLength;
}

float toneSample(uint32_t frame, uint16_t sampleRate, float frequency) {
  const float phase =
      static_cast<float>(frame % sampleRate) * frequency / sampleRate;
  return sinf(phase * 2.0f * PI);
}

int16_t clampPcm(float sample) {
  if (sample > 32767.0f) {
    sample = 32767.0f;
  } else if (sample < -32768.0f) {
    sample = -32768.0f;
  }
  return static_cast<int16_t>(sample);
}

void mixFrame(int16_t inputLeft, int16_t inputRight, const Distances& distances,
              float volume, uint16_t sampleRate, uint32_t frame,
              int16_t* outputLeft, int16_t* outputRight) {
  const bool leftBeep = beepIsActive(frame, distances.left, sampleRate);
  const bool rightBeep = beepIsActive(frame, distances.right, sampleRate);
  const bool downBeep = beepIsActive(frame, distances.down, sampleRate);

  const bool leftDanger = validDistance(distances.left) &&
                          distances.left <= kDangerCm && leftBeep;
  const bool rightDanger = validDistance(distances.right) &&
                           distances.right <= kDangerCm && rightBeep;
  const bool downDanger = validDistance(distances.down) &&
                          distances.down <= kDangerCm && downBeep;

  const float leftVolume = volume * (leftDanger || downDanger ? 0.25f : 1.0f);
  const float rightVolume =
      volume * (rightDanger || downDanger ? 0.25f : 1.0f);
  float left = inputLeft * leftVolume;
  float right = inputRight * rightVolume;
  constexpr float kBeepAmplitude = 9000.0f;

  if (leftBeep) {
    left += toneSample(frame, sampleRate, 1050.0f) * kBeepAmplitude;
  }
  if (rightBeep) {
    right += toneSample(frame, sampleRate, 1450.0f) * kBeepAmplitude;
  }
  if (downBeep) {
    const float downTone =
        toneSample(frame, sampleRate, 680.0f) * kBeepAmplitude;
    left += downTone;
    right += downTone;
  }

  *outputLeft = clampPcm(left);
  *outputRight = clampPcm(right);
}

uint8_t pcmToDac(int16_t sample) {
  const int32_t centered = static_cast<int32_t>(sample) / 256 + 128;
  return static_cast<uint8_t>(constrain(centered, 0, 255));
}

void outputFrame(int16_t left, int16_t right, uint16_t sampleRate) {
  dacWrite(kLeftDacPin, pcmToDac(left));
  dacWrite(kRightDacPin, pcmToDac(right));
  const uint32_t delayUs = (1000000UL + sampleRate / 2U) / sampleRate;
  delayMicroseconds(delayUs);
}

void onAudioData(const uint8_t* data, uint32_t length) {
  const uint32_t frameCount = length / 4U;
  if (frameCount == 0 || audioQueue == nullptr) {
    return;
  }

  const Distances distances = snapshotDistances();
  const float volume = masterVolume;
  const uint16_t sampleRate = outputSampleRate;
  uint32_t frameOffset = 0;

  while (frameOffset < frameCount) {
    AudioChunk chunk;
    const uint32_t remaining = frameCount - frameOffset;
    chunk.frameCount = static_cast<uint16_t>(
        remaining < kFramesPerChunk ? remaining : kFramesPerChunk);

    for (uint32_t i = 0; i < chunk.frameCount; ++i) {
      const uint32_t byteOffset = (frameOffset + i) * 4U;
      const int16_t inputLeft =
          static_cast<int16_t>(data[byteOffset] |
                               (static_cast<uint16_t>(data[byteOffset + 1])
                                << 8));
      const int16_t inputRight =
          static_cast<int16_t>(data[byteOffset + 2] |
                               (static_cast<uint16_t>(data[byteOffset + 3])
                                << 8));
      mixFrame(inputLeft, inputRight, distances, volume, sampleRate,
               callbackFrameCounter++, &chunk.samples[i * 2],
               &chunk.samples[i * 2 + 1]);
    }

    if (xQueueSend(audioQueue, &chunk, 0) != pdTRUE) {
      ++droppedAudioChunks;
    }
    frameOffset += chunk.frameCount;
  }
}

void onSampleRateChanged(uint16_t sampleRate) {
  if (sampleRate >= 16000 && sampleRate <= 48000) {
    outputSampleRate = sampleRate;
  }
}

void audioOutputTask(void*) {
  AudioChunk chunk;
  for (;;) {
    if (xQueueReceive(audioQueue, &chunk, pdMS_TO_TICKS(1)) == pdTRUE) {
      const uint16_t sampleRate = outputSampleRate;
      for (uint16_t i = 0; i < chunk.frameCount; ++i) {
        outputFrame(chunk.samples[i * 2], chunk.samples[i * 2 + 1],
                    sampleRate);
      }
      continue;
    }

    const uint16_t sampleRate = outputSampleRate;
    const Distances distances = snapshotDistances();
    for (uint32_t i = 0; i < kFramesPerChunk; ++i) {
      int16_t left = 0;
      int16_t right = 0;
      mixFrame(0, 0, distances, 0.0f, sampleRate, fallbackFrameCounter++,
               &left, &right);
      outputFrame(left, right, sampleRate);
    }
  }
}

class VolumeCharacteristicCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* characteristic) override {
    const std::string value = characteristic->getValue();
    if (value.length() == 0 || value.length() > 3) {
      Serial.println("Rejected invalid BLE volume value");
      return;
    }
    char* end = nullptr;
    const long percent = strtol(value.c_str(), &end, 10);
    if (end == value.c_str() || *end != '\0' || percent < 0 ||
        percent > 60) {
      Serial.println("Rejected BLE volume outside 0..60");
      return;
    }
    masterVolume = static_cast<float>(percent) / 100.0f;
  }
};

class ServerCallbacks : public BLEServerCallbacks {
  void onDisconnect(BLEServer*) override {
    BLEDevice::startAdvertising();
  }
};

void startBleSensorService() {
  BLEDevice::init(kBleName);
  if (BLEDevice::setMTU(128) != ESP_OK) {
    Serial.println("BLE MTU setup failed; JSON notifications may be truncated");
  }
  BLEServer* server = BLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());
  BLEService* service = server->createService(kServiceUuid);

  sensorCharacteristic = service->createCharacteristic(
      kSensorUuid, BLECharacteristic::PROPERTY_READ |
                       BLECharacteristic::PROPERTY_NOTIFY);
  sensorCharacteristic->addDescriptor(new BLE2902());
  sensorCharacteristic->setValue("{\"left\":-1,\"right\":-1,\"down\":-1,"
                                 "\"state\":\"clear\"}");

  BLECharacteristic* volumeCharacteristic = service->createCharacteristic(
      kVolumeUuid, BLECharacteristic::PROPERTY_READ |
                       BLECharacteristic::PROPERTY_WRITE);
  volumeCharacteristic->setCallbacks(new VolumeCharacteristicCallbacks());
  volumeCharacteristic->setValue("35");

  service->start();
  BLEAdvertising* advertising = BLEDevice::getAdvertising();
  advertising->addServiceUUID(kServiceUuid);
  advertising->setScanResponse(true);
  BLEDevice::startAdvertising();
}

}  // namespace

void setup() {
  Serial.begin(115200);
  analogReadResolution(12);

  for (size_t i = 0; i < kSensorCount; ++i) {
    pinMode(kTriggerPins[i], OUTPUT);
    digitalWrite(kTriggerPins[i], LOW);
    pinMode(kEchoPins[i], INPUT);
  }
  pinMode(kLeftDacPin, OUTPUT);
  pinMode(kRightDacPin, OUTPUT);

  audioQueue = xQueueCreate(kChunkQueueDepth, sizeof(AudioChunk));
  if (audioQueue == nullptr) {
    Serial.println("Audio queue allocation failed; rebooting");
    delay(1000);
    ESP.restart();
  }
  if (xTaskCreatePinnedToCore(audioOutputTask, "dac-output", 4096, nullptr, 3,
                              nullptr, 0) != pdPASS) {
    Serial.println("Audio output task creation failed; rebooting");
    delay(1000);
    ESP.restart();
  }

  a2dpSink.set_stream_reader(onAudioData, false);
  a2dpSink.set_sample_rate_callback(onSampleRateChanged);
  a2dpSink.start(kSpeakerName, true);

  startBleSensorService();
  Serial.println("WalkAid speaker and BLE sensor service started");
}

void loop() {
  const uint32_t now = millis();
  if (now - lastSensorUpdateMs >= kSensorUpdateMs) {
    lastSensorUpdateMs = now;
    updateSensorsAndNotify();
  }
  delay(1);
}
