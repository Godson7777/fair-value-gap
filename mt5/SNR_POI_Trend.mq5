//+------------------------------------------------------------------+
//| SNR + POI searah trend. Dihitung sekali per candle baru dan hanya |
//| memakai candle yang sudah close, jadi tidak repaint.              |
//+------------------------------------------------------------------+
#property version "1.10"
#include <Trade/Trade.mqh>

enum ENUM_PRESET
  {
   PRESET_MASTER,    // Rule Master (setting di bawah)
   PRESET_KANDIDAT   // Kandidat XAUUSD H1 (setting tetap)
  };
input ENUM_PRESET InpPreset = PRESET_MASTER; // Preset
input group "SNR (satuan harga simbol)"
input int    InpMonths = 6;       // Rentang (bulan, 1-12)
input int    InpMin    = 10;      // Minimal pantulan
input double InpStep   = 1.0;     // Langkah level
input double InpTol    = 0.3;     // Toleransi sentuh
input double InpGap    = 20.0;    // Jarak minimal antar SNR
input double InpRef    = 0.0;     // Harga acuan (0 = mati): toleransi dan jarak ikut harga
input group "Order"
input int    InpNth    = 2;       // POI ke-
input double InpRR     = 3.0;     // TP 1 :
input bool   InpOne    = false;   // Satu trade saja
input double InpRisk   = 1.0;     // Risiko per trade (% modal)
input double InpLot    = 0.0;     // Lot tetap (0 = pakai risiko %)
input long   InpMagic  = 26081;   // Magic number
input bool   InpShow   = true;    // Tampilkan garis SNR

//--- setting yang benar-benar dipakai (diisi di OnInit)
int    uMonths, uMin, uNth;
double uStep, uTol, uGap, uRef, uRR;
bool   uOne;

#define EPS 0.000000001
#define PRE "SNRPOI_"

MqlRates bars[];        // semua candle close yang sudah dimuat
int      nBars = 0;     // jumlah candle terpakai
int      first = 0;     // candle tertua di dalam rentang
int      cnt[];         // jumlah pantulan per level, index 0 = level base
int      base = 0;
int      snr[];         // SNR terpilih, dihitung dari candle sebelumnya
int      nSnr = 0;
bool     full = false;  // rentang sudah penuh
bool     waitBuy = false, waitSell = false;
long     span = 0;
CTrade   trade;

//--- pastikan array hitungan mencakup level lo..hi
void Cover(int lo, int hi)
  {
   int n = ArraySize(cnt);
   if(n > 0 && lo >= base && hi < base + n) return;
   int nb = (n > 0 ? MathMin(base, lo) : lo) - 500;
   int ne = (n > 0 ? MathMax(base + n - 1, hi) : hi) + 500;
   int tmp[];
   ArrayResize(tmp, ne - nb + 1);
   ArrayInitialize(tmp, 0);
   for(int i = 0; i < n; i++) tmp[base - nb + i] = cnt[i];
   ArrayResize(cnt, ne - nb + 1);
   for(int i = 0; i < ne - nb + 1; i++) cnt[i] = tmp[i];
   base = nb;
  }

//--- tambah (+1) atau buang (-1) satu candle dari hitungan pantulan
void Bump(int i, int s)
  {
   double tol = uRef > 0 ? uTol * bars[i].close / uRef : uTol;
   int p1 = (int)MathCeil((bars[i].low - tol) / uStep - EPS);
   int p2 = (int)MathFloor((bars[i].high + tol) / uStep + EPS);
   if(p1 > p2) return;
   double b1 = MathMin(bars[i].open, bars[i].close), b2 = MathMax(bars[i].open, bars[i].close);
   Cover(p1, p2);
   for(int p = p1; p <= p2; p++)
     {
      double x = p * uStep;
      if(!(b1 < x && x < b2)) cnt[p - base] += s;
     }
  }

//--- pilih SNR: pantulan terbanyak dulu, buang yang terlalu dekat
void SelectSnr()
  {
   long ord[];
   bool used[];
   int n = ArraySize(cnt), m = 0;
   ArrayResize(ord, n);
   ArrayResize(used, n);
   for(int i = 0; i < n; i++)
     {
      used[i] = false;
      if(cnt[i] >= uMin) ord[m++] = (long)cnt[i] * 100000000 + (n - 1 - i);
     }
   ArrayResize(ord, m);
   if(m > 0) ArraySort(ord);
   ArrayResize(snr, m);
   nSnr = 0;
   double gap = uRef > 0 ? uGap * bars[nBars - 1].close / uRef : uGap;
   int g = (int)MathCeil(gap / uStep - EPS) - 1;
   for(int j = m - 1; j >= 0; j--)
     {
      int i = n - 1 - (int)(ord[j] % 100000000);
      if(used[i]) continue;
      snr[nSnr++] = base + i;
      for(int q = MathMax(0, i - g); q <= MathMin(n - 1, i + g); q++) used[q] = true;
     }
  }

int Dir(int i)
  {
   if(bars[i].close > bars[i].open) return 1;
   if(bars[i].close < bars[i].open) return -1;
   return 0;
  }
double Body(int i) { return MathAbs(bars[i].close - bars[i].open); }

//--- cari POI ke-uNth yang valid, mundur dari candle konfirmasi j
bool FindPoi(int j, int d, double &entry, double &sl)
  {
   int found = 0;
   double edge = 0;
   for(int k = j - 1; k > first; k--)
     {
      if(Dir(k) != d) continue;
      for(int m = 1; m <= 2; m++)
        {
         int a = k - m;
         if(a < first) break;
         if(Dir(a) != d) continue;
         if(m == 1)
           {
            if(d * (bars[k].open - bars[a].close) < 0) continue;
           }
         else if(!(Body(k - 1) < MathMin(Body(a), Body(k)) && d * (bars[k].close - bars[a].close) > 0 && d * (bars[k].open - bars[a].open) > 0)) continue;
         double lo = MathMin(bars[a].close, bars[k].open), hi = MathMax(bars[a].close, bars[k].open);
         if(d == 1 ? hi >= bars[j].low : lo <= bars[j].high) continue;            // tertutup konfirmasi
         if(found > 0 && (d == 1 ? hi >= edge : lo <= edge)) continue;            // bertumpuk dengan POI sebelumnya
         found++;
         edge = (d == 1 ? lo : hi);
         if(found < uNth) continue;
         entry = (lo + hi) / 2;
         sl = (d == 1 ? bars[a].low : bars[a].high);
         return true;
        }
     }
   return false;
  }

//--- proses satu candle close. Mengembalikan arah setup baru: 1 buy, -1 sell, 0 tidak ada
int ProcessBar(const MqlRates &r, bool busy, double &entry, double &sl)
  {
   int i = nBars, sig = 0;
   if(ArraySize(bars) <= i) ArrayResize(bars, i + 5000);
   bars[i] = r;
   nBars++;
   while((long)bars[first].time <= (long)r.time - span) { Bump(first, -1); first++; full = true; }
   if(busy) { waitBuy = false; waitSell = false; }   // mode satu trade: setup baru diabaikan
   int d = Dir(i);
   if(waitBuy && d == -1)
     {
      waitBuy = false;
      if(FindPoi(i, 1, entry, sl)) sig = 1;
     }
   else if(waitSell && d == 1)
     {
      waitSell = false;
      if(FindPoi(i, -1, entry, sl)) sig = -1;
     }
   for(int s = 0; s < nSnr && i > 0 && !busy; s++)
     {
      double x = snr[s] * uStep;
      if(d == 1 && bars[i - 1].close <= x && r.close > x) waitBuy = true;
      if(d == -1 && bars[i - 1].close >= x && r.close < x) waitSell = true;
     }
   Bump(i, 1);
   if(full) SelectSnr();
   return full ? sig : 0;
  }

double Norm(double p)
  {
   double t = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   return t > 0 ? NormalizeDouble(MathRound(p / t) * t, _Digits) : NormalizeDouble(p, _Digits);
  }

double Lots(double dist)
  {
   double st = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP), lot = InpLot;
   if(lot <= 0)
     {
      double tv = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE), ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
      if(tv <= 0 || ts <= 0 || dist <= 0) return 0;
      lot = AccountInfoDouble(ACCOUNT_EQUITY) * InpRisk / 100 / (dist / ts * tv);
     }
   lot = NormalizeDouble(MathFloor(lot / st + EPS) * st, 8);
   if(lot < SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN)) return 0;
   return MathMin(lot, SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX));
  }

//--- setup termuda menggantikan limit lama; saat trade berjalan hanya boleh searah
void PlaceSetup(int d, double entry, double sl)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      if(PositionGetTicket(i) == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol || PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if((PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1) != d) return;
     }
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong tk = OrderGetTicket(i);
      if(tk == 0 || OrderGetString(ORDER_SYMBOL) != _Symbol || OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      if(!trade.OrderDelete(tk)) { Print("Limit lama gagal dihapus: ", trade.ResultRetcodeDescription()); return; }
     }
   double e = Norm(entry), s = Norm(sl), t = Norm(entry + uRR * (entry - sl)), lot = Lots(MathAbs(e - s));
   if(lot <= 0) { Print("Setup dilewati: risiko lebih kecil dari lot minimum broker."); return; }
   bool ok;
   if(d == 1)
     {
      double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      if(ask <= s) return;
      ok = ask > e ? trade.BuyLimit(lot, e, _Symbol, s, t) : trade.Buy(lot, _Symbol, 0, s, t);
     }
   else
     {
      double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      if(bid >= s) return;
      ok = bid < e ? trade.SellLimit(lot, e, _Symbol, s, t) : trade.Sell(lot, _Symbol, 0, s, t);
     }
   if(!ok) Print("Order gagal: ", trade.ResultRetcodeDescription());
  }

//--- mode satu trade: apakah ada trade EA ini sejak waktu from
bool Busy(datetime from)
  {
   if(!uOne) return false;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i) != 0 && PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagic) return true;
   if(!HistorySelect(from, TimeCurrent())) return false;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
     {
      ulong tk = HistoryDealGetTicket(i);
      if(tk != 0 && HistoryDealGetString(tk, DEAL_SYMBOL) == _Symbol && HistoryDealGetInteger(tk, DEAL_MAGIC) == InpMagic) return true;
     }
   return false;
  }

void DrawSnr()
  {
   ObjectsDeleteAll(0, PRE);
   if(!InpShow) return;
   for(int i = 0; i < nSnr; i++)
     {
      string nm = PRE + IntegerToString(i);
      ObjectCreate(0, nm, OBJ_HLINE, 0, 0, snr[i] * uStep);
      ObjectSetInteger(0, nm, OBJPROP_COLOR, clrRoyalBlue);
      ObjectSetInteger(0, nm, OBJPROP_STYLE, STYLE_DOT);
      ObjectSetInteger(0, nm, OBJPROP_BACK, true);
     }
   ChartRedraw(0);
  }

//--- proses semua candle close yang belum diproses. Hanya candle terakhir yang boleh memasang order
bool Update(bool canTrade)
  {
   datetime last = iTime(_Symbol, _Period, 1);
   if(last == 0) return false;
   datetime from = nBars > 0 ? bars[nBars - 1].time + 1 : (datetime)((long)last - span - 30 * 86400);
   if(from > last) return true;
   MqlRates r[];
   int n = CopyRates(_Symbol, _Period, from, last, r);
   if(n <= 0) return false;
   bool busy = canTrade && Busy(r[0].time);
   for(int i = 0; i < n; i++)
     {
      double e = 0, s = 0;
      int sig = ProcessBar(r[i], busy, e, s);
      if(sig != 0 && canTrade && i == n - 1) PlaceSetup(sig, e, s);
     }
   DrawSnr();
   return true;
  }

int OnInit()
  {
   if(InpMonths < 1 || InpMonths > 12 || InpMin < 1 || InpStep <= 0 || InpGap <= 0 || InpTol < 0 || InpNth < 1 || InpRR <= 0) return INIT_PARAMETERS_INCORRECT;
   bool k = InpPreset == PRESET_KANDIDAT;
   uMonths = k ? 6 : InpMonths;
   uMin    = k ? 80 : InpMin;
   uStep   = k ? 1.0 : InpStep;
   uTol    = k ? 1.5 : InpTol;
   uGap    = k ? 40.0 : InpGap;
   uRef    = k ? 4400.0 : InpRef;
   uNth    = k ? 1 : InpNth;
   uRR     = k ? 5.0 : InpRR;
   uOne    = k || InpOne;
   if(!uOne && AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
     {
      Print("Rule ini butuh akun hedging, karena bisa ada beberapa trade dengan SL dan TP sendiri. Atau nyalakan Satu trade saja.");
      return INIT_FAILED;
     }
   ArrayResize(bars, 0);
   ArrayResize(cnt, 0);
   ArrayResize(snr, 0);
   nBars = 0; first = 0; nSnr = 0; base = 0; full = false; waitBuy = false; waitSell = false;
   span = (long)uMonths * 2628000;
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetTypeFillingBySymbol(_Symbol);
   return INIT_SUCCEEDED;
  }

void OnDeinit(const int reason) { ObjectsDeleteAll(0, PRE); }

void OnTick()
  {
   static datetime seen = 0;
   datetime now = iTime(_Symbol, _Period, 0);
   if(nBars > 0 && now == seen) return;
   bool warm = nBars == 0;                 // pertama jalan: hanya memuat riwayat
   if(Update(!warm)) seen = now;
  }
//+------------------------------------------------------------------+
