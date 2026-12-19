#!/usr/bin/env python3
"""OpenWeatherMap → tmb-server metrics collector.

Polls the OpenWeatherMap Current Weather API for a set of cities and pushes
the results as Prometheus metrics via Remote Write 1.0 to a tmb-server.

Environment variables:
  OPENWEATHERMAP_API_KEY   API key from openweathermap.org (required)
  TMB_WRITE_URL            Remote write endpoint (default: http://localhost:9099/api/v1/write)
  TMB_WRITE_TOKEN          Bearer token for the write endpoint (optional)
  CITIES                   Comma-separated city names (default: a global spread)
  POLL_INTERVAL_SECONDS    Seconds between polls (default: 60)
"""

import os
import struct
import sys
import time
import urllib.request
import urllib.error
import urllib.parse
import json

try:
    import snappy
except ImportError:
    print("FATAL: python-snappy not installed", file=sys.stderr)
    sys.exit(1)

# ---- Config ----
API_KEY = os.environ.get("OPENWEATHERMAP_API_KEY", "")
WRITE_URL = os.environ.get("TMB_WRITE_URL", "http://localhost:9099/api/v1/write")
WRITE_TOKEN = os.environ.get("TMB_WRITE_TOKEN", "")
POLL_INTERVAL = int(os.environ.get("POLL_INTERVAL_SECONDS", "60"))
CITIES = os.environ.get("CITIES", "London,New York,Tokyo,Sydney,Sao Paulo,Cairo,Mumbai,Paris,Lagos,Berlin").split(",")

# ---- Minimal protobuf encoding for Prometheus Remote Write 1.0 ----

def varint(n):
    out = b""
    while n > 0x7F:
        out += bytes([(n & 0x7F) | 0x80])
        n >>= 7
    return out + bytes([n])

def tag(field, wire_type):
    return varint((field << 3) | wire_type)

def length_delim(field, data):
    return tag(field, 2) + varint(len(data)) + data

def string_field(field, s):
    return length_delim(field, s.encode())

def double_field(field, d):
    return tag(field, 1) + struct.pack("<d", d)

def int64_field(field, i):
    return tag(field, 0) + varint(i)

def label(name, value):
    return string_field(1, name) + string_field(2, value)

def sample(value, timestamp_ms):
    return double_field(1, value) + int64_field(2, timestamp_ms)

def timeseries(labels, samples):
    msg = b""
    for l in labels:
        msg += length_delim(1, label(*l))
    for s in samples:
        msg += length_delim(2, sample(*s))
    return msg

def write_request(series_list):
    msg = b""
    for ts in series_list:
        msg += length_delim(1, ts)
    return msg

# ---- OpenWeatherMap polling ----

def fetch_weather(city):
    """Fetch current weather for a city. Returns a dict of metric_name -> value."""
    url = f"https://api.openweathermap.org/data/2.5/weather?q={urllib.parse.quote(city)}&appid={API_KEY}&units=metric"
    req = urllib.request.Request(url)
    with urllib.request.urlopen(req, timeout=15) as resp:
        data = json.loads(resp.read())
    
    metrics = {}
    main = data.get("main", {})
    wind = data.get("wind", {})
    clouds = data.get("clouds", {})
    rain = data.get("rain", {})
    snow = data.get("snow", {})
    sys_data = data.get("sys", {})
    
    metrics["temperature_celsius"] = main.get("temp")
    metrics["feels_like_celsius"] = main.get("feels_like")
    metrics["temp_min_celsius"] = main.get("temp_min")
    metrics["temp_max_celsius"] = main.get("temp_max")
    metrics["pressure_hpa"] = main.get("pressure")
    metrics["humidity_percent"] = main.get("humidity")
    metrics["visibility_meters"] = data.get("visibility")
    metrics["wind_speed_ms"] = wind.get("speed")
    metrics["wind_direction_degrees"] = wind.get("deg")
    metrics["wind_gust_ms"] = wind.get("gust")
    metrics["cloudiness_percent"] = clouds.get("all")
    metrics["rain_1h_mm"] = rain.get("1h", 0.0)
    metrics["rain_3h_mm"] = rain.get("3h", 0.0)
    metrics["snow_1h_mm"] = snow.get("1h", 0.0)
    metrics["snow_3h_mm"] = snow.get("3h", 0.0)
    metrics["sunrise_timestamp"] = sys_data.get("sunrise")
    metrics["sunset_timestamp"] = sys_data.get("sunset")
    metrics["country_code"] = None  # string label, handled separately
    
    return {
        "metrics": {k: v for k, v in metrics.items() if v is not None},
        "city": data.get("name", city),
        "country": sys_data.get("country", ""),
        "weather_main": data.get("weather", [{}])[0].get("main", ""),
        "weather_description": data.get("weather", [{}])[0].get("description", ""),
    }

# ---- Remote write ----

def push_metrics(all_data, timestamp_ms):
    """Push all collected metrics to tmb-server via Remote Write."""
    series_list = []
    
    for data in all_data:
        city = data["city"]
        country = data["country"]
        weather = data["weather_main"]
        
        base_labels = [
            ("city", city),
            ("country", country),
            ("job", "openweathermap"),
        ]
        
        for metric_name, value in data["metrics"].items():
            if value is None:
                continue
            labels = [("__name__", f"openweathermap_{metric_name}")] + base_labels
            # Add weather condition as a label for the temperature metric
            if metric_name == "temperature_celsius":
                labels.append(("condition", weather))
            series_list.append(timeseries(labels, [(float(value), timestamp_ms)]))
    
    if not series_list:
        return
    
    payload = snappy.compress(write_request(series_list))
    
    req = urllib.request.Request(WRITE_URL, data=payload, method="POST")
    req.add_header("Content-Type", "application/x-protobuf")
    req.add_header("Content-Encoding", "snappy")
    req.add_header("X-Prometheus-Remote-Write-Version", "0.1.0")
    if WRITE_TOKEN:
        req.add_header("Authorization", f"Bearer {WRITE_TOKEN}")
    
    with urllib.request.urlopen(req, timeout=30) as resp:
        if resp.status not in (200, 204):
            raise Exception(f"Write failed: HTTP {resp.status}")

# ---- Main loop ----

def main():
    if not API_KEY:
        print("FATAL: OPENWEATHERMAP_API_KEY not set", file=sys.stderr)
        sys.exit(1)
    
    print(f"OpenWeatherMap collector starting")
    print(f"  Write URL: {WRITE_URL}")
    print(f"  Cities: {', '.join(CITIES)}")
    print(f"  Poll interval: {POLL_INTERVAL}s")
    
    while True:
        try:
            now_ms = int(time.time() * 1000)
            all_data = []
            errors = 0
            
            for city in CITIES:
                city = city.strip()
                if not city:
                    continue
                try:
                    data = fetch_weather(city)
                    all_data.append(data)
                except Exception as e:
                    print(f"  ERROR fetching {city}: {e}", file=sys.stderr)
                    errors += 1
            
            if all_data:
                push_metrics(all_data, now_ms)
                total_metrics = sum(len(d["metrics"]) for d in all_data)
                print(f"  Pushed {total_metrics} metrics from {len(all_data)} cities (errors: {errors})")
            else:
                print(f"  No data collected (errors: {errors})", file=sys.stderr)
            
        except Exception as e:
            print(f"  ERROR in poll loop: {e}", file=sys.stderr)
        
        time.sleep(POLL_INTERVAL)

if __name__ == "__main__":
    main()
