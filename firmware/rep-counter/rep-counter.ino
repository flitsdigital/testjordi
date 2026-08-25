// ============================================================
//  REP COUNTER — RELIABLE MODE
//  Seeed XIAO nRF52840 Sense · LSM6DS3TR-C
//
//  Alleen zo betrouwbaar mogelijk reps tellen.
//  Geen ROM. Geen absolute positie.
//  2 geldige richtingswisselingen = 1 rep.
//
//  DIT IS DE REFERENTIE-IMPLEMENTATIE. Afgesteld door de maker op echte sets,
//  betrouwbaar in de gym. Niet aanpassen zonder dat hij erom vraagt — ook de
//  constantes niet. Wijkt een afgeleide (RepPipeline, rep-monitor.html) hiervan
//  af, dan heeft dit bestand gelijk.
//
//  Afwijkingen t.o.v. de versie van de maker, allebei gemarkeerd met [+]:
//    - Wire.setClock(400000)  in setup()
//    - measuredHz en het hz:-veld in printData()
//  Geen van beide raakt de telling.
//
//  Serial 115200:
//    R        volledige reset / kalibratie
//    D1->GND  fysieke resetknop
//
//  Uitvoer, één regel per 20 ms, voor de Serial Plotter of rep-monitor.html:
//    acc:<m/s²> vel:<proxy> dir:<-1|0|1> rep:<0|1> count:<n> hz:<gemeten>
// ============================================================

#include <LSM6DS3.h>
#include <Wire.h>
#include <math.h>

LSM6DS3 imu(I2C_MODE, 0x6A);

#define RESET_BUTTON_PIN D1

// ------------------------------------------------------------
//  SENSOR
// ------------------------------------------------------------
const float G           = 9.80665f;
const float SAMPLE_RATE = 208.0f;
const float SAMPLE_DT   = 1.0f / SAMPLE_RATE;

// ------------------------------------------------------------
//  FILTERING
// ------------------------------------------------------------
const float ACC_ALPHA = 0.18f;                 // verticale acceleratie smoothing

// Orientatiecorrectie. Alleen sterk als de sensor rustig is: tijdens een rep
// zit de beweging zelf in de accelerometer, en die mag `up` niet meesleuren.
const float ORIENTATION_ALPHA_STATIC = 0.025f;
const float ORIENTATION_ALPHA_MOVING = 0.0015f;

// ------------------------------------------------------------
//  REP DETECTION
//  accelDeadband wordt bij kalibratie uit de gemeten ruis gezet.
// ------------------------------------------------------------
float accelDeadband = 0.08f;

float START_VELOCITY    = 0.045f;
float REVERSE_VELOCITY  = 0.045f;
float MIN_PEAK_VELOCITY = 0.055f;
float MIN_HALF_ENERGY   = 0.030f;

const unsigned long MIN_HALF_TIME   = 150;     // ms tussen twee wisselingen
const unsigned long MAX_HALF_TIME   = 7000;    // langer door: opnieuw synchroniseren
const unsigned long IDLE_RESET_TIME = 8000;    // lang stil: vergeet de halve rep

// ------------------------------------------------------------
//  STATE
// ------------------------------------------------------------
float gyroBiasX = 0, gyroBiasY = 0, gyroBiasZ = 0;

float ax = 0, ay = 0, az = 0;
float gx = 0, gy = 0, gz = 0;

// De fysiek verticale richting, uitgedrukt in sensor-X/Y/Z.
// Hierdoor maakt de montagehoek niet uit.
float upX = 0, upY = 0, upZ = 1;

float gravityReferenceG = 1.0f;
float rawVerticalAccel  = 0;
float verticalAccel     = 0;
float accelNoise        = 0;

// Snelheidsproxy. GEEN echte snelheid — alleen het teken telt:
// positief = omhoog, negatief = omlaag. Daardoor is drift veel minder erg.
float velocity = 0;
const float VELOCITY_LEAK = 0.9985f;

enum Direction { UNKNOWN, UP, DOWN };
Direction direction = UNKNOWN;

unsigned long reps = 0;
int halfCycles = 0;

float halfEnergy   = 0;
float peakVelocity = 0;

unsigned long halfStartTime    = 0;
unsigned long lastMovementTime = 0;
unsigned long stillStart       = 0;
bool          stableNow        = false;
unsigned long repPulseUntil    = 0;
unsigned long previousMicros   = 0;

bool          oldButton      = HIGH;
unsigned long lastButtonTime = 0;

// [+] Toegevoegd. Gemeten lussnelheid. De filterconstantes hierboven zijn per
//     sample gekozen voor 208 Hz; haalt de lus dat niet, dan gedragen ze zich
//     anders. Alleen meten, verandert niets aan de telling.
float measuredHz = 0;

// ============================================================
//  SETUP
// ============================================================
void setup() {
    Serial.begin(115200);
    pinMode(RESET_BUTTON_PIN, INPUT_PULLUP);
    delay(1000);

    Serial.println();
    Serial.println("===============================");
    Serial.println("  RELIABLE REP COUNTER");
    Serial.println("===============================");

    imu.settings.accelEnabled    = 1;
    imu.settings.accelRange      = 4;
    imu.settings.accelSampleRate = 208;
    imu.settings.accelBandWidth  = 100;

    imu.settings.gyroEnabled    = 1;
    imu.settings.gyroRange      = 500;
    imu.settings.gyroSampleRate = 208;
    imu.settings.gyroBandWidth  = 100;

    if (imu.begin() != 0) {
        Serial.println("ERROR: IMU niet gevonden");
        while (1) delay(100);
    }

    // [+] Toegevoegd. Zes losse I2C-transacties per sample maal 208 Hz haalt
    //     100 kHz niet. Raakt de telling niet, maakt 208 Hz haalbaar.
    Wire.setClock(400000);

    resetSystem();
    previousMicros = micros();
}

// ============================================================
//  LOOP
// ============================================================
void loop() {
    checkReset();

    unsigned long now = micros();
    float dt = (now - previousMicros) / 1000000.0f;
    if (dt < SAMPLE_DT) return;
    previousMicros = now;

    measuredHz = measuredHz * 0.99f + (1.0f / dt) * 0.01f;   // [+]
    if (dt > 0.03f) dt = SAMPLE_DT;

    readIMU();
    updateOrientation(dt);
    calculateVerticalAccel();
    updateStillDetection();
    updateVelocity(dt);
    updateRepDetection(dt);
    printData();
}

// ============================================================
//  IMU
// ============================================================
void readIMU() {
    ax = imu.readFloatAccelX();
    ay = imu.readFloatAccelY();
    az = imu.readFloatAccelZ();

    gx = imu.readFloatGyroX() - gyroBiasX;
    gy = imu.readFloatGyroY() - gyroBiasY;
    gz = imu.readFloatGyroZ() - gyroBiasZ;
}

// ============================================================
//  ORIENTATION
//  `up` is een wereldvaste richting gezien vanuit een draaiende
//  sensor, dus hij verandert met -omega x up.
// ============================================================
void updateOrientation(float dt) {
    float wx = gx * DEG_TO_RAD;
    float wy = gy * DEG_TO_RAD;
    float wz = gz * DEG_TO_RAD;

    upX += -(wy * upZ - wz * upY) * dt;
    upY += -(wz * upX - wx * upZ) * dt;
    upZ += -(wx * upY - wy * upX) * dt;
    normalizeUp();

    float accMag = sqrt(ax * ax + ay * ay + az * az);
    float gravityDifference = fabs(accMag - gravityReferenceG);

    // Alleen vertrouwen als de magnitude ongeveer 1 g is.
    if (gravityDifference >= 0.10f) return;

    float mx = ax / accMag;
    float my = ay / accMag;
    float mz = az / accMag;

    float gyroMag = sqrt(gx * gx + gy * gy + gz * gz);
    float alpha = (gravityDifference < 0.035f && gyroMag < 4.0f)
                      ? ORIENTATION_ALPHA_STATIC
                      : ORIENTATION_ALPHA_MOVING;

    upX = upX * (1.0f - alpha) + mx * alpha;
    upY = upY * (1.0f - alpha) + my * alpha;
    upZ = upZ * (1.0f - alpha) + mz * alpha;
    normalizeUp();
}

void normalizeUp() {
    float mag = sqrt(upX * upX + upY * upY + upZ * upZ);
    if (mag < 0.001f) { upX = 0; upY = 0; upZ = 1; return; }
    upX /= mag; upY /= mag; upZ /= mag;
}

// ============================================================
//  VERTICAL ACCEL
// ============================================================
void calculateVerticalAccel() {
    float verticalG = ax * upX + ay * upY + az * upZ;
    rawVerticalAccel = (verticalG - gravityReferenceG) * G;

    verticalAccel = verticalAccel * (1.0f - ACC_ALPHA) + rawVerticalAccel * ACC_ALPHA;
    if (fabs(verticalAccel) < accelDeadband) verticalAccel = 0;

    // Zwaartekrachtoffset langzaam bijleren, alleen als er niets gebeurt.
    // Dit vangt de schaalfout van de accelerometer op.
    if (stableNow) {
        gravityReferenceG = gravityReferenceG * 0.9995f + verticalG * 0.0005f;
    }
}

// ============================================================
//  STILL DETECTION
// ============================================================
void updateStillDetection() {
    float accMag  = sqrt(ax * ax + ay * ay + az * az);
    float gyroMag = sqrt(gx * gx + gy * gy + gz * gz);

    bool candidate = fabs(accMag - gravityReferenceG) < 0.035f
                     && gyroMag < 4.0f
                     && fabs(verticalAccel) < accelDeadband * 2.0f;

    if (!candidate) {
        stableNow = false;
        stillStart = 0;
        lastMovementTime = millis();
        return;
    }
    if (stillStart == 0) stillStart = millis();
    if (millis() - stillStart > 180) stableNow = true;
}

// ============================================================
//  VELOCITY PROXY
// ============================================================
void updateVelocity(float dt) {
    velocity += verticalAccel * dt;
    velocity *= VELOCITY_LEAK;

    // Rustig apparaat: sneller naar nul. De richting blijft wel staan, zodat
    // een constante snelheid geen valse omkering kan maken.
    if (stableNow) {
        velocity *= 0.88f;
        if (fabs(velocity) < 0.008f) velocity = 0;
    }
}

// ============================================================
//  REP DETECTION
// ============================================================
void updateRepDetection(float dt) {
    unsigned long now = millis();

    if (direction == UNKNOWN) {
        if (velocity >  START_VELOCITY) beginDirection(UP);
        if (velocity < -START_VELOCITY) beginDirection(DOWN);
        return;
    }

    halfEnergy += fabs(verticalAccel) * dt;
    if (fabs(velocity) > peakVelocity) peakVelocity = fabs(velocity);

    unsigned long halfTime = now - halfStartTime;

    if (halfTime > MAX_HALF_TIME) {
        Serial.println("SYNC RESET");
        direction = UNKNOWN;
        halfCycles = 0;
        velocity = 0;
        resetHalf();
        return;
    }

    if (direction == UP && velocity < -REVERSE_VELOCITY) {
        if (validHalfCycle(halfTime)) registerReversal(DOWN);
        return;
    }
    if (direction == DOWN && velocity > REVERSE_VELOCITY) {
        if (validHalfCycle(halfTime)) registerReversal(UP);
        return;
    }

    if (stableNow && now - lastMovementTime > IDLE_RESET_TIME) {
        direction = UNKNOWN;
        halfCycles = 0;
        velocity = 0;
        resetHalf();
    }
}

void beginDirection(Direction newDirection) {
    direction    = newDirection;
    halfCycles   = 0;
    halfStartTime = millis();
    halfEnergy   = 0;
    peakVelocity = fabs(velocity);
    Serial.println(direction == UP ? "UP" : "DOWN");
}

bool validHalfCycle(unsigned long halfTime) {
    if (halfTime     < MIN_HALF_TIME)      return false;
    if (peakVelocity < MIN_PEAK_VELOCITY)  return false;
    if (halfEnergy   < MIN_HALF_ENERGY)    return false;
    return true;
}

void registerReversal(Direction newDirection) {
    halfCycles++;
    direction = newDirection;

    // Een omkering is een fysiek keerpunt: daar is de snelheid per definitie nul.
    velocity = 0;
    resetHalf();

    Serial.print("TURN ");
    Serial.println(halfCycles);

    if (halfCycles >= 2) {
        reps++;
        halfCycles = 0;
        repPulseUntil = millis() + 180;
        Serial.println();
        Serial.print("REP ");
        Serial.println(reps);
        Serial.println();
    }
}

void resetHalf() {
    halfStartTime = millis();
    halfEnergy    = 0;
    peakVelocity  = 0;
}

// ============================================================
//  RESET
// ============================================================
void resetSystem() {
    Serial.println();
    Serial.println("Houd apparaat stil...");

    reps = 0;
    halfCycles = 0;
    direction = UNKNOWN;
    velocity = 0;
    verticalAccel = 0;
    rawVerticalAccel = 0;
    stableNow = false;
    stillStart = 0;

    calibrateSensor();
    resetHalf();
    lastMovementTime = millis();

    Serial.println();
    Serial.println("KLAAR - REPS = 0");
    Serial.println();
}

// ============================================================
//  CALIBRATION
//  Blijft opnieuw beginnen tot het apparaat echt stilligt. Kalibreren
//  op bewegende data geeft een scheve verticale as, en dan loopt de
//  snelheidsproxy binnen seconden naar tientallen m/s.
// ============================================================
void calibrateSensor() {
    const int SAMPLES = 300;

    while (true) {
        float sumAX = 0, sumAY = 0, sumAZ = 0;
        float sumGX = 0, sumGY = 0, sumGZ = 0;
        float minMag = 100, maxMag = 0, maxGyro = 0;

        for (int i = 0; i < SAMPLES; i++) {
            float tax = imu.readFloatAccelX();
            float tay = imu.readFloatAccelY();
            float taz = imu.readFloatAccelZ();
            float tgx = imu.readFloatGyroX();
            float tgy = imu.readFloatGyroY();
            float tgz = imu.readFloatGyroZ();

            float am = sqrt(tax * tax + tay * tay + taz * taz);
            float gm = sqrt(tgx * tgx + tgy * tgy + tgz * tgz);

            if (am < minMag)  minMag  = am;
            if (am > maxMag)  maxMag  = am;
            if (gm > maxGyro) maxGyro = gm;

            sumAX += tax; sumAY += tay; sumAZ += taz;
            sumGX += tgx; sumGY += tgy; sumGZ += tgz;
            delay(5);
        }

        if ((maxMag - minMag) > 0.05f || maxGyro > 12.0f) {
            Serial.println("Beweging gezien, opnieuw...");
            delay(300);
            continue;
        }

        gyroBiasX = sumGX / SAMPLES;
        gyroBiasY = sumGY / SAMPLES;
        gyroBiasZ = sumGZ / SAMPLES;

        float avgX = sumAX / SAMPLES;
        float avgY = sumAY / SAMPLES;
        float avgZ = sumAZ / SAMPLES;
        float mag  = sqrt(avgX * avgX + avgY * avgY + avgZ * avgZ);

        upX = avgX / mag;
        upY = avgY / mag;
        upZ = avgZ / mag;
        gravityReferenceG = mag;

        // Pass 2: de eigen ruis van deze sensor meten, en daar de deadband uit.
        float noiseSum = 0, noiseSqSum = 0;
        for (int i = 0; i < 250; i++) {
            float tax = imu.readFloatAccelX();
            float tay = imu.readFloatAccelY();
            float taz = imu.readFloatAccelZ();

            float verticalG = tax * upX + tay * upY + taz * upZ;
            float a = (verticalG - gravityReferenceG) * G;

            noiseSum   += a;
            noiseSqSum += a * a;
            delay(5);
        }

        float mean = noiseSum / 250.0f;
        float variance = (noiseSqSum / 250.0f) - mean * mean;
        if (variance < 0) variance = 0;
        accelNoise = sqrt(variance);

        accelDeadband = accelNoise * 4.0f;
        if (accelDeadband < 0.06f) accelDeadband = 0.06f;
        if (accelDeadband > 0.16f) accelDeadband = 0.16f;

        Serial.print("Accel noise: "); Serial.println(accelNoise, 4);
        Serial.print("Deadband: ");    Serial.println(accelDeadband, 4);
        Serial.println("Kalibratie OK");
        break;
    }
}

// ============================================================
//  RESET INPUT
// ============================================================
void checkReset() {
    if (Serial.available()) {
        char c = Serial.read();
        if (c == 'r' || c == 'R') {
            resetSystem();
            previousMicros = micros();
            return;
        }
    }

    bool button = digitalRead(RESET_BUTTON_PIN);
    if (oldButton == HIGH && button == LOW) {
        if (millis() - lastButtonTime > 300) {
            lastButtonTime = millis();
            resetSystem();
            previousMicros = micros();
        }
    }
    oldButton = button;
}

// ============================================================
//  OUTPUT
// ============================================================
void printData() {
    static unsigned long lastPrint = 0;
    if (millis() - lastPrint < 20) return;
    lastPrint = millis();

    int dirValue = 0;
    if (direction == UP)   dirValue =  1;
    if (direction == DOWN) dirValue = -1;

    int repPulse = millis() < repPulseUntil ? 1 : 0;

    Serial.print("acc:");    Serial.print(verticalAccel, 3);
    Serial.print(" vel:");   Serial.print(velocity, 3);
    Serial.print(" dir:");   Serial.print(dirValue);
    Serial.print(" rep:");   Serial.print(repPulse);
    Serial.print(" count:"); Serial.print(reps);
    Serial.print(" hz:");    Serial.println(measuredHz, 0);   // [+]
}
