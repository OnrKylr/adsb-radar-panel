// ADS-B Radar Panel - aircraft / route / airline / navaid lookup service.
//  - Offline source: the OpenSky aircraft database that dump1090 downloads (aircraft-database.csv)
//  - Online source (optional): api.adsbdb.com (free, no API key)
//  - Navaids and airports: OurAirports open data (public domain)
//  - Station (town) name: GeoNames cities1000 (CC BY 4.0), looked up offline
// Online lookups run in the background on a single thread, rate-limited,
// and results are cached on disk so the same aircraft is never asked twice.
// Compiled at runtime by Windows PowerShell 5.1 Add-Type (C# 5 syntax).
using System;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;

public static class AdsbLookup
{
    class Entry { public string Json; public long Ticks; public bool Ok; }

    static readonly ConcurrentDictionary<string, Entry> Cache = new ConcurrentDictionary<string, Entry>();
    static readonly ConcurrentDictionary<string, byte> Pending = new ConcurrentDictionary<string, byte>();
    static readonly BlockingCollection<string> Queue = new BlockingCollection<string>();
    static readonly Regex HexRx = new Regex("^[0-9A-F]{6}$");
    static readonly Regex FlightRx = new Regex("^([A-Z]{3})[0-9][0-9A-Z]{0,4}$");

    static volatile Dictionary<string, string[]> Local;
    static volatile bool LocalLoading;
    static string CachePath;
    static volatile bool Dirty;
    static volatile string LastError = "";
    static long LastFailTicks;
    static int FetchedCount;

    public static void Start(string csvPath, string cachePath)
    {
        CachePath = cachePath;
        try { ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12; } catch { }
        LoadCache();
        // The database may not exist yet on the very first run (dump1090 downloads it),
        // so keep checking until it appears.
        var t = new Thread(() =>
        {
            while (Local == null)
            {
                if (File.Exists(csvPath) && (DateTime.UtcNow - File.GetLastWriteTimeUtc(csvPath)).TotalSeconds > 20)
                {
                    LocalLoading = true;
                    LoadCsv(csvPath);
                    if (Local != null) break;
                }
                Thread.Sleep(30000);
            }
        });
        t.IsBackground = true; t.Start();
        var w = new Thread(WorkLoop); w.IsBackground = true; w.Start();
        var s = new Thread(SaveLoop); s.IsBackground = true; s.Start();
    }

    // ---------------- Offline aircraft database ----------------
    static void LoadCsv(string path)
    {
        var d = new Dictionary<string, string[]>(600000, StringComparer.OrdinalIgnoreCase);
        try
        {
            using (var sr = new StreamReader(path, Encoding.UTF8))
            {
                string line = sr.ReadLine();
                while ((line = sr.ReadLine()) != null)
                {
                    var f = ParseCsv(line);
                    if (f.Count < 14) continue;
                    string hex = f[0].Trim().ToUpperInvariant();
                    if (hex.Length != 6) continue;
                    string manu = f[3].Length > 0 ? f[3] : f[2];
                    if (f[1].Length == 0 && f[5].Length == 0 && f[4].Length == 0 && f[9].Length == 0 && f[13].Length == 0) continue;
                    // registration, manufacturer, model, type code, operator, operator ICAO, owner
                    d[hex] = new string[] { f[1], manu, f[4], f[5], f[9], f[11], f[13] };
                }
            }
            Local = d;
        }
        catch (Exception e) { LastError = "local-db: " + e.Message; }
        LocalLoading = false;
    }

    static List<string> ParseCsv(string line)
    {
        var res = new List<string>(28);
        var sb = new StringBuilder();
        bool q = false;
        for (int i = 0; i < line.Length; i++)
        {
            char c = line[i];
            if (q)
            {
                if (c == '"')
                {
                    if (i + 1 < line.Length && line[i + 1] == '"') { sb.Append('"'); i++; }
                    else q = false;
                }
                else sb.Append(c);
            }
            else if (c == '"') q = true;
            else if (c == ',') { res.Add(sb.ToString()); sb.Length = 0; }
            else sb.Append(c);
        }
        res.Add(sb.ToString());
        return res;
    }

    // ---------------- Disk cache ----------------
    static void LoadCache()
    {
        try
        {
            if (!File.Exists(CachePath)) return;
            foreach (var line in File.ReadAllLines(CachePath, Encoding.UTF8))
            {
                var p = line.Split(new[] { '\t' }, 4);
                if (p.Length < 4) continue;
                long ticks;
                if (!long.TryParse(p[1], out ticks)) continue;
                Cache[p[0]] = new Entry { Ticks = ticks, Ok = p[2] == "1", Json = p[3] };
            }
        }
        catch (Exception e) { LastError = "cache: " + e.Message; }
    }

    public static void Save()
    {
        if (!Dirty || CachePath == null) return;
        try
        {
            var sb = new StringBuilder();
            foreach (var kv in Cache)
            {
                string json = (kv.Value.Json ?? "").Replace("\r", " ").Replace("\n", " ").Replace("\t", " ");
                sb.Append(kv.Key).Append('\t').Append(kv.Value.Ticks).Append('\t').Append(kv.Value.Ok ? "1" : "0").Append('\t').Append(json).Append('\n');
            }
            Directory.CreateDirectory(Path.GetDirectoryName(CachePath));
            string tmp = CachePath + ".tmp";
            File.WriteAllText(tmp, sb.ToString(), new UTF8Encoding(false));
            if (File.Exists(CachePath)) File.Delete(CachePath);
            File.Move(tmp, CachePath);
            Dirty = false;
        }
        catch (Exception e) { LastError = "cache-save: " + e.Message; }
    }

    static void SaveLoop()
    {
        while (true) { Thread.Sleep(20000); Save(); }
    }

    static bool IsFresh(string key, Entry e)
    {
        double hours = TimeSpan.FromTicks(DateTime.UtcNow.Ticks - e.Ticks).TotalHours;
        bool route = key.StartsWith("c:");
        if (!e.Ok) return hours < (route ? 6 : 24);
        return hours < (route ? 12 : 24 * 30);
    }

    static Entry Get(string key, bool online)
    {
        Entry e;
        bool has = Cache.TryGetValue(key, out e);
        if (online && (!has || !IsFresh(key, e)))
        {
            bool backoff = TimeSpan.FromTicks(DateTime.UtcNow.Ticks - Interlocked.Read(ref LastFailTicks)).TotalSeconds < 30;
            if (!backoff && Pending.TryAdd(key, 0)) Queue.Add(key);
        }
        return has ? e : null;
    }

    // ---------------- Online lookups (adsbdb.com) ----------------
    static string UrlFor(string key)
    {
        string v = key.Substring(2);
        if (key.StartsWith("a:")) return "https://api.adsbdb.com/v0/aircraft/" + v;
        if (key.StartsWith("c:")) return "https://api.adsbdb.com/v0/callsign/" + v;
        if (key.StartsWith("l:")) return "https://api.adsbdb.com/v0/airline/" + v;
        return null;
    }

    static string HttpGet(string url, out int code)
    {
        var req = (HttpWebRequest)WebRequest.Create(url);
        req.Timeout = 8000; req.ReadWriteTimeout = 8000;
        req.UserAgent = "adsb-panel/1.0";
        req.Accept = "application/json";
        HttpWebResponse resp = null;
        try { resp = (HttpWebResponse)req.GetResponse(); }
        catch (WebException we)
        {
            resp = we.Response as HttpWebResponse;
            if (resp == null) throw;
        }
        using (resp)
        using (var sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
        {
            code = (int)resp.StatusCode;
            return sr.ReadToEnd();
        }
    }

    static void WorkLoop()
    {
        foreach (var key in Queue.GetConsumingEnumerable())
        {
            try
            {
                string url = UrlFor(key);
                if (url != null)
                {
                    int code;
                    string body = HttpGet(url, out code);
                    if (code == 200 || code == 404 || code == 400)
                    {
                        bool ok = code == 200 && body.IndexOf("\"response\":\"unknown", StringComparison.OrdinalIgnoreCase) < 0;
                        Cache[key] = new Entry { Json = ok ? body : "", Ticks = DateTime.UtcNow.Ticks, Ok = ok };
                        Dirty = true;
                        Interlocked.Increment(ref FetchedCount);
                        LastError = "";
                    }
                    else
                    {
                        LastError = "HTTP " + code;
                        Interlocked.Exchange(ref LastFailTicks, DateTime.UtcNow.Ticks);
                        Thread.Sleep(code == 429 ? 60000 : 5000);
                    }
                }
            }
            catch (Exception e)
            {
                LastError = e.Message;
                Interlocked.Exchange(ref LastFailTicks, DateTime.UtcNow.Ticks);
                Thread.Sleep(10000);
            }
            finally
            {
                byte b; Pending.TryRemove(key, out b);
            }
            Thread.Sleep(300);
        }
    }

    // ---------------- Panel request ----------------
    static string Str(IDictionary<string, object> d, string k)
    {
        object v;
        if (d == null || !d.TryGetValue(k, out v) || v == null) return "";
        return Convert.ToString(v, System.Globalization.CultureInfo.InvariantCulture);
    }
    static Dictionary<string, object> Obj(IDictionary<string, object> d, string k)
    {
        object v;
        if (d == null || !d.TryGetValue(k, out v)) return null;
        return v as Dictionary<string, object>;
    }
    static void Put(Dictionary<string, object> d, string k, string v)
    {
        if (!string.IsNullOrEmpty(v) && v.Trim().Length > 0) d[k] = v.Trim();
    }

    static Dictionary<string, object> AircraftInfo(string hex, bool online, JavaScriptSerializer js)
    {
        var r = new Dictionary<string, object>();
        string[] l;
        var loc = Local;
        if (loc != null && loc.TryGetValue(hex, out l))
        {
            Put(r, "reg", l[0]); Put(r, "manufacturer", l[1]); Put(r, "model", l[2]); Put(r, "type", l[3]);
            Put(r, "operator", l[4]); Put(r, "operatorIcao", l[5]); Put(r, "owner", l[6]);
            r["src"] = "local";
        }
        var e = Get("a:" + hex, online);
        if (e != null && e.Ok)
        {
            try
            {
                var root = js.Deserialize<Dictionary<string, object>>(e.Json);
                var ac = Obj(Obj(root, "response"), "aircraft");
                if (ac != null)
                {
                    Put(r, "reg", Str(ac, "registration")); Put(r, "type", Str(ac, "icao_type"));
                    Put(r, "model", Str(ac, "type")); Put(r, "manufacturer", Str(ac, "manufacturer"));
                    Put(r, "owner", Str(ac, "registered_owner")); Put(r, "operatorIcao", Str(ac, "registered_owner_operator_flag_code"));
                    Put(r, "country", Str(ac, "registered_owner_country_name"));
                    Put(r, "photo", Str(ac, "url_photo")); Put(r, "thumb", Str(ac, "url_photo_thumbnail"));
                    r["src"] = r.ContainsKey("src") ? "local+adsbdb" : "adsbdb";
                }
            }
            catch { }
        }
        return r.Count > 0 ? r : null;
    }

    static Dictionary<string, object> Airport(Dictionary<string, object> a)
    {
        if (a == null) return null;
        var r = new Dictionary<string, object>();
        Put(r, "iata", Str(a, "iata_code")); Put(r, "icao", Str(a, "icao_code")); Put(r, "name", Str(a, "name"));
        Put(r, "city", Str(a, "municipality")); Put(r, "country", Str(a, "country_name"));
        object la, lo;
        if (a.TryGetValue("latitude", out la) && a.TryGetValue("longitude", out lo) && la != null && lo != null)
        {
            try { r["lat"] = Convert.ToDouble(la); r["lon"] = Convert.ToDouble(lo); } catch { }
        }
        return r;
    }

    static Dictionary<string, object> Airline(Dictionary<string, object> a)
    {
        if (a == null) return null;
        var r = new Dictionary<string, object>();
        Put(r, "name", Str(a, "name")); Put(r, "icao", Str(a, "icao")); Put(r, "iata", Str(a, "iata"));
        Put(r, "country", Str(a, "country")); Put(r, "callsign", Str(a, "callsign"));
        return r.ContainsKey("name") ? r : null;
    }

    static Dictionary<string, object> RouteInfo(string cs, bool online, JavaScriptSerializer js)
    {
        var e = Get("c:" + cs, online);
        if (e == null || !e.Ok) return null;
        try
        {
            var fr = Obj(Obj(js.Deserialize<Dictionary<string, object>>(e.Json), "response"), "flightroute");
            if (fr == null) return null;
            var r = new Dictionary<string, object>();
            var al = Airline(Obj(fr, "airline")); if (al != null) r["airline"] = al;
            var o = Airport(Obj(fr, "origin")); if (o != null) r["origin"] = o;
            var d = Airport(Obj(fr, "destination")); if (d != null) r["dest"] = d;
            Put(r, "iata", Str(fr, "callsign_iata"));
            return r;
        }
        catch { return null; }
    }

    static Dictionary<string, object> AirlineInfo(string icao, bool online, JavaScriptSerializer js)
    {
        var e = Get("l:" + icao, online);
        if (e == null || !e.Ok) return null;
        try
        {
            var root = js.Deserialize<Dictionary<string, object>>(e.Json);
            object resp;
            if (!root.TryGetValue("response", out resp)) return null;
            var list = resp as ArrayList;
            if (list != null)
                foreach (object o in list)
                {
                    var a = o as Dictionary<string, object>;
                    if (a != null && Str(a, "icao").Equals(icao, StringComparison.OrdinalIgnoreCase)) return Airline(a);
                }
            return null;
        }
        catch { return null; }
    }

    // ---------------- Navigation data (OurAirports, public domain) ----------------
    // navaids.csv: VOR / DME / NDB / TACAN; airports.csv: airports.
    // Files are downloaded to panel\cache and refreshed every 30 days.
    static string NavDir;
    static volatile List<Dictionary<string, object>> Navaids;
    static volatile List<Dictionary<string, object>> Airports;
    static volatile string NavStatus = "waiting";

    public static void StartNav(string dir)
    {
        NavDir = dir;
        var t = new Thread(NavLoad); t.IsBackground = true; t.Start();
    }

    static string EnsureFile(string name, string url)
    {
        string path = Path.Combine(NavDir, name);
        bool stale = !File.Exists(path) || (DateTime.UtcNow - File.GetLastWriteTimeUtc(path)).TotalDays > 30;
        if (stale)
        {
            try
            {
                Directory.CreateDirectory(NavDir);
                NavStatus = "downloading " + name;
                var req = (HttpWebRequest)WebRequest.Create(url);
                req.Timeout = 60000; req.ReadWriteTimeout = 60000; req.UserAgent = "adsb-panel/1.0";
                string tmp = path + ".tmp";
                using (var resp = req.GetResponse())
                using (var src = resp.GetResponseStream())
                using (var dst = File.Create(tmp)) src.CopyTo(dst);
                if (new FileInfo(tmp).Length < 10000) throw new Exception("incomplete download");
                if (File.Exists(path)) File.Delete(path);
                File.Move(tmp, path);
            }
            catch (Exception e)
            {
                LastError = "navdata: " + e.Message;
                if (!File.Exists(path)) return null;   // fall back to the previous copy if there is one
            }
        }
        return path;
    }

    static Dictionary<string, int> Header(List<string> h)
    {
        var d = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        for (int i = 0; i < h.Count; i++) d[h[i]] = i;
        return d;
    }
    static string Col(List<string> f, Dictionary<string, int> h, string k)
    {
        int i; return h.TryGetValue(k, out i) && i < f.Count ? f[i] : "";
    }
    static double Num(string s)
    {
        double v; return double.TryParse(s, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out v) ? v : double.NaN;
    }

    // ---------------- Place names (GeoNames cities1000, CC BY 4.0) ----------------
    // Used to name the station after the nearest town. Looked up offline: coordinates never leave the computer.
    static volatile double[] PlLat, PlLon;
    static volatile string[] PlName, PlCc;

    static void LoadPlaces()
    {
        string zp = EnsureFile("cities1000.zip", "https://download.geonames.org/export/dump/cities1000.zip");
        if (zp == null) return;
        var la = new List<double>(160000); var lo = new List<double>(160000);
        var nm = new List<string>(160000); var cc = new List<string>(160000);
        using (var z = System.IO.Compression.ZipFile.OpenRead(zp))
        {
            var entry = z.GetEntry("cities1000.txt");
            if (entry == null) return;
            using (var sr = new StreamReader(entry.Open(), Encoding.UTF8))
            {
                string line;
                while ((line = sr.ReadLine()) != null)
                {
                    // geonameid, name, asciiname, alternatenames, lat, lon, class, code, country, ...
                    var f = line.Split('\t');
                    if (f.Length < 9 || f[6] != "P") continue;
                    string code = f[7];
                    if (code == "PPLX" || code == "PPLH" || code == "PPLQ" || code == "PPLW" || code == "PPLCH") continue;
                    double a = Num(f[4]), b = Num(f[5]);
                    if (double.IsNaN(a) || double.IsNaN(b)) continue;
                    la.Add(a); lo.Add(b); nm.Add(f[1]); cc.Add(f[8]);
                }
            }
        }
        PlName = nm.ToArray(); PlCc = cc.ToArray(); PlLon = lo.ToArray(); PlLat = la.ToArray();
    }

    static Dictionary<string, object> PlaceNear(double lat, double lon)
    {
        var pla = PlLat; var plo = PlLon; var pn = PlName; var pc = PlCc;
        if (pla == null || plo == null || pn == null || pc == null) return null;
        int best = -1; double bd = double.MaxValue;
        double cosLat = Math.Cos(lat * Math.PI / 180);
        for (int i = 0; i < pla.Length; i++)
        {
            double dy = pla[i] - lat;
            if (dy > 1 || dy < -1) continue;              // quick reject (~110 km)
            double dx = (plo[i] - lon) * cosLat;
            double d = dx * dx + dy * dy;
            if (d < bd) { bd = d; best = i; }
        }
        if (best < 0) return null;
        double km = Km(lat, lon, pla[best], plo[best]);
        if (km > 50) return null;
        var r = new Dictionary<string, object>();
        r["name"] = pn[best]; r["cc"] = pc[best]; r["km"] = Math.Round(km, 1);
        return r;
    }

    public static string Place(double lat, double lon)
    {
        var res = new Dictionary<string, object>();
        res["place"] = PlaceNear(lat, lon);
        res["ready"] = PlLat != null;
        return new JavaScriptSerializer().Serialize(res);
    }

    static void NavLoad()
    {
        try { LoadPlaces(); } catch (Exception e) { LastError = "places: " + e.Message; }
        try
        {
            string np = EnsureFile("navaids.csv", "https://davidmegginson.github.io/ourairports-data/navaids.csv");
            if (np != null)
            {
                var list = new List<Dictionary<string, object>>();
                using (var sr = new StreamReader(np, Encoding.UTF8))
                {
                    var h = Header(ParseCsv(sr.ReadLine()));
                    string line;
                    while ((line = sr.ReadLine()) != null)
                    {
                        var f = ParseCsv(line);
                        double la = Num(Col(f, h, "latitude_deg")), lo = Num(Col(f, h, "longitude_deg"));
                        if (double.IsNaN(la) || double.IsNaN(lo)) continue;
                        var d = new Dictionary<string, object>();
                        d["id"] = Col(f, h, "ident"); d["name"] = Col(f, h, "name"); d["type"] = Col(f, h, "type");
                        d["freq"] = Num(Col(f, h, "frequency_khz")); d["lat"] = la; d["lon"] = lo;
                        list.Add(d);
                    }
                }
                Navaids = list;
            }
            string ap = EnsureFile("airports.csv", "https://davidmegginson.github.io/ourairports-data/airports.csv");
            if (ap != null)
            {
                var list = new List<Dictionary<string, object>>();
                using (var sr = new StreamReader(ap, Encoding.UTF8))
                {
                    var h = Header(ParseCsv(sr.ReadLine()));
                    string line;
                    while ((line = sr.ReadLine()) != null)
                    {
                        var f = ParseCsv(line);
                        string type = Col(f, h, "type");
                        if (type != "large_airport" && type != "medium_airport" && type != "small_airport") continue;
                        double la = Num(Col(f, h, "latitude_deg")), lo = Num(Col(f, h, "longitude_deg"));
                        if (double.IsNaN(la) || double.IsNaN(lo)) continue;
                        var d = new Dictionary<string, object>();
                        d["icao"] = Col(f, h, "ident"); d["iata"] = Col(f, h, "iata_code"); d["name"] = Col(f, h, "name");
                        d["city"] = Col(f, h, "municipality"); d["size"] = type == "large_airport" ? 3 : type == "medium_airport" ? 2 : 1;
                        d["lat"] = la; d["lon"] = lo;
                        list.Add(d);
                    }
                }
                Airports = list;
            }
            NavStatus = (Navaids != null && Airports != null && PlLat != null) ? "ready" : "incomplete";
        }
        catch (Exception e) { NavStatus = "error"; LastError = "navdata: " + e.Message; }
    }

    static double Km(double la1, double lo1, double la2, double lo2)
    {
        double r = Math.PI / 180, dp = (la2 - la1) * r, dl = (lo2 - lo1) * r;
        double h = Math.Sin(dp / 2) * Math.Sin(dp / 2) + Math.Cos(la1 * r) * Math.Cos(la2 * r) * Math.Sin(dl / 2) * Math.Sin(dl / 2);
        return 12742 * Math.Asin(Math.Min(1, Math.Sqrt(h)));
    }

    public static string NavData(double lat, double lon, double radiusKm)
    {
        var res = new Dictionary<string, object>();
        var na = new List<object>(); var ap = new List<object>();
        var n = Navaids; var a = Airports;
        if (n != null) foreach (var d in n) if (Km(lat, lon, (double)d["lat"], (double)d["lon"]) <= radiusKm) na.Add(d);
        if (a != null) foreach (var d in a) if (Km(lat, lon, (double)d["lat"], (double)d["lon"]) <= radiusKm) ap.Add(d);
        res["navaids"] = na; res["airports"] = ap; res["status"] = NavStatus;
        res["place"] = PlaceNear(lat, lon);
        var js = new JavaScriptSerializer(); js.MaxJsonLength = 8 * 1024 * 1024;
        return js.Serialize(res);
    }

    public static string Lookup(string body)
    {
        var js = new JavaScriptSerializer();
        js.MaxJsonLength = 8 * 1024 * 1024;
        var req = js.Deserialize<Dictionary<string, object>>(body ?? "{}") ?? new Dictionary<string, object>();
        object onl;
        bool online = req.TryGetValue("online", out onl) && onl is bool && (bool)onl;
        object itemsObj;
        req.TryGetValue("items", out itemsObj);
        var items = itemsObj as ArrayList;

        var outAc = new Dictionary<string, object>();
        var outRt = new Dictionary<string, object>();
        var outAl = new Dictionary<string, object>();
        int n = 0;
        if (items != null)
            foreach (object o in items)
            {
                if (++n > 300) break;
                var it = o as Dictionary<string, object>;
                if (it == null) continue;
                string hex = Str(it, "hex").Trim().ToUpperInvariant();
                string cs = Str(it, "cs").Trim().ToUpperInvariant();
                if (HexRx.IsMatch(hex) && !outAc.ContainsKey(hex))
                {
                    var a = AircraftInfo(hex, online, js);
                    if (a != null) outAc[hex] = a;
                }
                var m = FlightRx.Match(cs);
                if (m.Success)
                {
                    if (!outRt.ContainsKey(cs)) { var r = RouteInfo(cs, online, js); if (r != null) outRt[cs] = r; }
                    string pre = m.Groups[1].Value;
                    if (!outAl.ContainsKey(pre)) { var l = AirlineInfo(pre, online, js); if (l != null) outAl[pre] = l; }
                }
            }

        var svc = new Dictionary<string, object>();
        var loc = Local;
        svc["online"] = online;
        svc["localCount"] = loc != null ? loc.Count : 0;
        svc["localLoading"] = LocalLoading;
        svc["cacheSize"] = Cache.Count;
        svc["pending"] = Pending.Count;
        svc["fetched"] = FetchedCount;
        svc["lastError"] = LastError ?? "";

        var res = new Dictionary<string, object>();
        res["aircraft"] = outAc; res["routes"] = outRt; res["airlines"] = outAl; res["service"] = svc;
        return js.Serialize(res);
    }
}
