# Kalpak Faz 1 — Detaylı Teknik Tasarım Belgesi

Bu belge, `kalpak` (Kemal `1.15.0` tabanı) projesinde **DSL sadeliğinden, güvenlik sertleştirmelerinden ve RFC uyumluluğundan ödün vermeden** tek çekirdek performansını ~2x–3x artırmak, istek başına heap tahsisini (`bytes/req`) %70–85 düşürmek ve çok çekirdekli kilit çekişmesini (lock contention) ortadan kaldırmak için **Faz 1** değişikliklerinin uygulanabilir teknik tasarımını tanımlar.

---

## 1. Hedefler, Metrikler ve Korunacak Sözleşmeler (Kırmızı Çizgiler)

### 1.1 Sayısal Hedefler

| Metrik | Mevcut Kemal (`1.15.0`) Beklentisi | Faz 1 Hedefi | Ölçüm Aracı |
| :--- | :--- | :--- | :--- |
| **Tek çekirdek plaintext (`GET /`)** | ~85k req/s (README bazlı) | **160k–220k+ req/s** | `benchmarks/run.sh` / `loadgen.ts` |
| **Tek çekirdek JSON (`GET /json`)** | ~50k req/s | **130k–180k+ req/s** | `benchmarks/run.sh` / `loadgen.ts` |
| **İstek başına tahsis (Plaintext API)** | Ölçülecek (`alloc_profile.cr`) | **≤ %25** (mevcut bazın en az %75 altı) | `benchmarks/alloc_profile.cr` (`GC.stats.total_bytes`) |
| **İstek başına tahsis (`env.json`)** | Ara `String` + Context overhead | **0 ara JSON String** (`to_json(@response)`) | `benchmarks/alloc_profile.cr` |
| **Çok çekirdek ölçeklenme (`KEMAL_SPEC_WORKERS=4`)** | Global `@cache_mutex` + `@in_flight` atomic çekişmesi | **0 route mutex çekişmesi** | `KEMAL_SPEC_WORKERS=4 crystal spec` |

### 1.2 Korunacak Sözleşmeler (Dokunulmaz Test ve Güvenlik Kontratları)

Kod tabanındaki mevcut `spec/` dosyaları ve `1.14–1.15` güvenlik yamaları aşağıdaki sözleşmeleri zorunlu kılar. Faz 1 içindeki hiçbir optimizasyon bu kontratları bozamaz:

1. **Handler Zinciri Boyutu ve Sırası ([config_spec.cr](file:///c:/Users/dsi/source/repos/kalpak/spec/config_spec.cr#L44-L49)):**
   `Kemal.config.setup` sonrası varsayılan zincir + 1 custom handler toplam **7 handler** üretmelidir (`InitHandler`, `RequestLogHandler`, `HeadRequestHandler`, `ExceptionHandler`, `StaticFileHandler`, `<Custom>`, `WebSocketHandler`, `RouteHandler` — `logging = false` iken `spec_helper.cr`'de 6 + 1 = 7). Bu nedenle `WebSocketHandler` ve `StaticFileHandler` zincirden tamamen silinmek yerine **O(1) zero-allocation fast-path** ile atlanmalıdır.
2. **Varsayılan `Content-Type` ve `Date` Başlıkları ([init_handler_spec.cr](file:///c:/Users/dsi/source/repos/kalpak/spec/init_handler_spec.cr#L4-L24), [README.md](file:///c:/Users/dsi/source/repos/kalpak/README.md#L197)):**
   `InitHandler`, `Content-Type` ayarlanmamışsa `text/html` atamalı ve `Date` başlığını `Time.utc`'ye en fazla 1 saniye yakın tutmalıdır.
3. **Spec Sıfırlama API'leri ([spec_helper.cr](file:///c:/Users/dsi/source/repos/kalpak/spec/spec_helper.cr#L142-L148)):**
   `RouteHandler::INSTANCE.routes=`, `cached_routes=`, `FilterHandler::INSTANCE.tree=`, `WebSocketHandler::INSTANCE.routes=` setter'ları ve `Kemal.config.clear` mevcut imzalarıyla çalışmaya devam etmelidir.
4. **URL Parametre İzolasyonu ([context_spec.cr](file:///c:/Users/dsi/source/repos/kalpak/spec/context_spec.cr#L133-L146)):**
   `URI.decode` işlemi önbelleğe alınmış/paylaşılan route parametre sözlüğünü asla mutasyona uğratmamalıdır.
5. **Standalone Handler Davranışı ([websocket_handler_spec.cr](file:///c:/Users/dsi/source/repos/kalpak/spec/websocket_handler_spec.cr#L59-L76), [route_handler_spec.cr](file:///c:/Users/dsi/source/repos/kalpak/spec/route_handler_spec.cr#L1043-L1060)):**
   `RouteHandler` tek başına (veya `ExceptionHandler` arkasında manuel zincirle) çağrıldığında eşleşmeyen route için `Kemal::Exceptions::RouteNotFound`, yanlış metod için `MethodNotAllowed`, geçersiz request line için `BadRequest` fırlatabilmelidir.
6. **Güvenlik ve RFC Kontratları:**
   - **GHSA-x97g-6h7h-q9w6 ([route_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/route_handler.cr#L308-L312), [utils.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/helpers/utils.cr#L33-L76)):** RFC 9110 metod token doğrulaması ve origin-form `/` sınır kontrolü korunur (`GE T/admin` ve `GET/admin /secret` mutlaka `400 Bad Request` + `Connection: close` alır).
   - **GHSA-89xc-29wg-6mm5 ([filter_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/filter_handler.cr#L75-L120)):** Router filtreleri `ws` handshake'leri dahil korunur.
   - **RFC 9110 §15.5.6 (`405 + Allow`)** ve **RFC 10008 (`QUERY` Content-Type zorunluluğu)** birebir korunur.

---

## 2. Alt Tasarım 1.1 — Method-Indexed Hibrit Router

**Hedef dosyalar:** [src/kemal/route_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/route_handler.cr), [src/kemal/helpers/utils.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/helpers/utils.cr), [src/kemal/ext/context.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/ext/context.cr)

### 2.1 Mevcut Sorunlar
- `lookup_route(verb, path)` her istekte `"/#{verb}#{path}"` String'i allocate ediyor.
- `LRUCache` erişimi her istekte `@cache_mutex.synchronize` alıyor ve linked-list mutasyonu yaptığı için çok çekirdekte kilit çekişmesi yaratıyor.
- `Utils.routable?(verb, path)` metod byte'larını her istekte tek tek tarıyor; `process_request` içinde aynı kontrol ikinci kez yapılıyor.

### 2.2 Yeni Tasarım

#### A) Sabit Metod Sınıflandırıcı (`HTTPMethod`)
Bilinen HTTP metodları için döngüsüz `case` ile O(1) sınıflandırma yapılır; yalnızca bilinmeyen metodlar `Utils.valid_method?` byte döngüsüne düşer:

```crystal
enum HTTPMethod : UInt8
  GET     = 0
  HEAD    = 1
  POST    = 2
  PUT     = 3
  PATCH   = 4
  DELETE  = 5
  OPTIONS = 6
  QUERY   = 7
  OTHER   = 8
end

def self.classify_method(method : String) : HTTPMethod
  case method
  when "GET"     then HTTPMethod::GET
  when "HEAD"    then HTTPMethod::HEAD
  when "POST"    then HTTPMethod::POST
  when "PUT"     then HTTPMethod::PUT
  when "PATCH"   then HTTPMethod::PATCH
  when "DELETE"  then HTTPMethod::DELETE
  when "OPTIONS" then HTTPMethod::OPTIONS
  when "QUERY"   then HTTPMethod::QUERY
  else                HTTPMethod::OTHER
  end
end
```

- `classified != HTTPMethod::OTHER` ise metodun geçerli RFC 9110 token'ı olduğu garantidir — `Utils.valid_method?` çağrılmaz.
- `classified == HTTPMethod::OTHER` ise `Utils.valid_method?(method)` ile tam RFC 9110 kontrolü yapılır (GHSA-x97g-6h7h-q9w6 korunur).
- `Context` üzerinde request başına bir kez doğrulama sonucu veya `classified` tutularak `lookup_route` + `process_request` içindeki çift kontrol teke indirilir.

#### B) İki Katmanlı (Statik + Dinamik) Kilitsiz Arama
Her HTTP metodu (`0..7`) ve `OTHER` için ayrı tablo tutulur (`StaticArray(Hash(String, Route), 8)` + custom method fallback `Hash(String, Hash(String, Route))`):

1. **Katman A — Statik Route Tablosu (Zero-Allocation, Lock-Free):**
   - `:` veya `*` içermeyen tüm route'lar (`/`, `/health`, `/api/v1/users`) doğrudan `@static_routes[method_idx][path]` içinde saklanır.
   - Arama sırasında **hiç String birleştirme yok**, **hiç `Mutex` yok**, **hiç `LRUCache` yok**, **hiç `Radix::Result` veya `Hash` tahsisi yok**.
   - `HEAD` isteği için: önce `@static_routes[HEAD][path]?` bakılır; yoksa `@static_routes[GET][path]?` kontrol edilir.
   - Uygulama `listen` aşamasına geçtiğinde statik hash tabloları sadece okunur (read-only) olduğundan çoklu thread/fiber okuması tamamen thread-safe'dir.

2. **Katman B — Dinamik / Parametreli Route Trie'si:**
   - Parametreli (`/users/:id`) veya wildcard (`/files/*filepath`) route'lar için iki aşamalı geçiş:
     - *Adım 1 (Hızlı kazanım):* Statik route'lar `@static_routes`'a gider; dinamik route'lar metod bazlı `Radix::Tree(Route)` içinde tutulur. `path` direkt anahtar olarak kullanılır (`"/#{method}#{path}"` birleştirmesi kalkar).
     - *Adım 2 (Tam zero-alloc trie):* `luislavena/radix` her `find` çağrısında `Radix::Result` sınıfı + `Hash(String, String)` allocate ettiği için, Kalpak'a özel `struct RouteMatch` döndüren segment bazlı compressed trie yazılır.
     - `struct RouteMatch` stack üzerinde taşınır (`getter route : Route?`, `getter param_count : UInt8`, sabit 4 elemanlı `StaticArray({String, String}, 4)` + 4'ten fazla parametre için nadir taşma dizisi). Böylece 1–4 parametreli route'larda (`GET /users/:id`) **sıfır heap tahsisi** ile eşleşme sağlanır; `Hash(String, String)` yalnızca `env.params.url` ilk kez çağrıldığında oluşturulur (bu da [context_spec.cr](file:///c:/Users/dsi/source/repos/kalpak/spec/context_spec.cr#L133-L146) cache izolasyonunu doğal olarak garanti eder, `.dup` gerekmez).

3. **405 `Allow` Hesaplama (`allowed_methods(path)`):**
   - `@registered_methods_mask : UInt8` bitmask'i ile kayıtlı bilinen metodlar tutulur.
   - `allowed_methods` yalnızca bitmask'te aktif olan metodların `@static_routes[m][path]?` ve dinamik trie'sini sorgular; anahtar birleştirme yapmaz.

4. **Geriye Uyumluluk Köprüsü (`spec_helper.cr` ve harici kullanıcılar için):**
   - `RouteHandler#routes=` çağrıldığında (spec'lerde her testten sonra `Radix::Tree(Route).new` atanıyor) `@static_routes` ve dinamik trie'ler otomatik temizlenip verilen ağaçtan yeniden inşa edilir.
   - `RouteHandler#lookup_route(verb, path) : Radix::Result(Route)` public API'si korunur; iç sıcak yol (`Context#route_lookup` / `RouteHandler#process_request`) ise sıfır tahsisli `lookup_match(verb, path) : RouteMatch` metodunu kullanır.

---

## 3. Alt Tasarım 1.2 — Zero-Cost Middleware Fast-Paths

### 3.1 `WebSocketHandler` ([src/kemal/websocket_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/websocket_handler.cr))
**Mevcut sorun:** Hiç `ws` route'u tanımlı olmasa bile her HTTP isteğinde `context.ws_route_found?` çalışıyor; bu da `"/ws" + path` String'i ve `Radix::Result` allocate ediyor.

**Değişiklik:**
- `WebSocketHandler` içinde `@has_routes : Bool = false` alanı tutulur (`add_route` çağrısında `true`, `routes=` setter'ında `collect_has_routes(@routes.root)` ile güncellenir).
- `has_routes?` getter'ı açılır.
- `call(context)` ilk satırı şu sırayla çalışır:
  ```crystal
  return call_next(context) unless @has_routes && WebSocketHandler.upgrade_request?(context.request) && context.ws_route_found?
  ```
- `upgrade_request?` yalnızca `Upgrade` başlığı mevcutsa (`request.headers["Upgrade"]?`) kontrol yaptığı için, normal HTTP API isteklerinde **tek bir hash lookup** dışında sıfır tahsis ve sıfır radix araması yapılır.
- `FilterHandler#call` içindeki `WebSocketHandler.handshake?(context)` de başına `WebSocketHandler::INSTANCE.has_routes? &&` ekler.

### 3.2 `StaticFileHandler` ([src/kemal/static_file_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/static_file_handler.cr))
**Mevcut sorun:** Varsayılan açık olan `StaticFileHandler`, her `GET`/`HEAD` API isteğinde `URI.decode`, `Path.posix`, `Path#expand`, `File.info?` (`stat` syscall) çalıştırıyor.

**Değişiklik:**
1. **`public_dir` Yoksa Anında Geçiş:**
   `Kemal.config.setup` veya `StaticFileHandler#initialize` sırasında `@public_dir_exists` önbelleğe alınır; ancak çalışma zamanında sonradan oluşturulan dizinleri (ve spec'leri) kırmamak için üretim modunda (`env == "production"`) bir kez kontrol edilir veya opsiyonel statik dosya indeksi kullanılır.
2. **Opsiyonel Başlangıç Dosya İndeksi (`static_index`):**
   - `Kemal.config.serve_static` içinde `"cache_index" => true` (veya `env == "production"` için varsayılan/opt-in) ile açılışta `public_folder` altındaki dosyaların normalize edilmiş yolları bir `Set(String)` içine indekslenir.
   - İstek geldiğinde:
     - Önce ucuz kontrol: `path == "/"` (index yoksa) veya `!@static_paths.includes?(path)` ve path içinde `.` segmenti (`/.` veya `..`) yoksa **tek bir `Set#includes?` ile sıfır syscall, sıfır `Path` tahsisiyle `call_next(context)`** çağrılır!
     - Path içinde `/./` veya `/../` veya `%2e` gibi non-canonical kalıplar varsa, güvenlik ve yönlendirme sözleşmesini korumak için mevcut `super` / `redirect_non_canonical?` yoluna düşülür.

### 3.3 `InitHandler` ([src/kemal/init_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/init_handler.cr))
**Mevcut sorunlar:**
- Her istekte `Time.utc` çağrısı + atomic `CachedDate` kontrolü.
- Her istekte tek bir `@in_flight : Atomic(Int32)` üzerinde `add(1)` / `sub(1)` (çok çekirdekte cache-line bouncing).
- Her yanıta `Content-Type: text/html` yazılıp JSON API'lerde hemen ezilmesi.

**Değişiklikler:**
1. **Cache-Line Padded Sharded `in_flight` Sayacı:**
   - 64 elemanlı sabit bir dizi; her slot 64 byte hizalı bir struct (`@value : Atomic(Int32)` + 60 byte padding) olarak tanımlanır, böylece farklı CPU çekirdekleri aynı cache-line'ı paylaşmaz (false sharing sıfırlanır).
   - İstek girişinde slot `Fiber.current.object_id & 63` (veya `Thread.current.object_id & 63`) ile seçilir, `add(1)` / `sub(1)` yapılır.
   - `InitHandler#in_flight` tüm 64 slotu toplar (`sum`), graceful shutdown drain davranışı %100 aynı kalır.
2. **Arka Plan `Date` Ticker'ı:**
   - `@cached_date : Atomic(String)` tutulur.
   - İlk `date_header` çağrısında (veya `Kemal.run` açılışında) senkron olarak ilk tarih formatlanıp yazılır (böylece [init_handler_spec.cr](file:///c:/Users/dsi/source/repos/kalpak/spec/init_handler_spec.cr#L14-L24) testinde anında güncel tarih bulunur) ve ardından her 500ms–1000ms'de bir çalışan tek bir arka plan fiber'ı `@cached_date`'i günceller. Sıcak yoldaki her istekten `Time.utc` çağrısı kalkar.
3. **`Content-Type` Varsayılanı:**
   - [init_handler_spec.cr#L4-L12](file:///c:/Users/dsi/source/repos/kalpak/spec/init_handler_spec.cr#L4-L12) `InitHandler.call` döndükten hemen sonra `context.response.headers["Content-Type"].should eq "text/html"` beklediği için `InitHandler#call` içindeki atama **kalmalıdır**. Ancak `HTTP::Headers` tarafında `"Content-Type"` yoksa tek seferlik sabit `"text/html"` string literal atanır (zaten tahsis yapmaz).

---

## 4. Alt Tasarım 1.3 — Allocation Diyeti

**Hedef dosyalar:** [src/kemal/ext/context.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/ext/context.cr), [src/kemal/param_parser.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/param_parser.cr), [src/kemal/filter_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/filter_handler.cr)

### 4.1 `HTTP::Server::Context` Tembel Alanlar ve Streaming JSON
1. **Lazy `@store` ([context.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/ext/context.cr#L13)):**
   ```crystal
   @store : Hash(String, StoreTypes)? = nil

   def get(name : String)
     store = @store
     raise KeyError.new("Missing hash key: #{name.inspect}") unless store
     store[name]
   end

   def set(name : String, value : StoreTypes)
     (@store ||= {} of String => StoreTypes)[name] = value
   end

   def get?(name : String)
     @store.try(&.[name]?)
   end
   ```
   `env.set` kullanmayan her istek için **1 `Hash` tahsisi ve bucket dizisi tamamen kalkar**.

2. **Streaming `env.json(data)` ([context.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/ext/context.cr#L167-L170)):**
   ```crystal
   def json(data, *, content_type : String = "application/json") : Nil
     @response.content_type = content_type
     data.to_json(@response)
   end
   ```
   `data.to_json` ara String üretmek yerine doğrudan `HTTP::Server::Response` buffer'ına (`IO`) yazar.

3. **`Context#params` Gereksiz `ws_route_lookup` Kaldırma ([context.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/ext/context.cr#L20-L27)):**
   ```crystal
   def params
     @params ||= begin
       if Kemal::WebSocketHandler::INSTANCE.has_routes? &&
          Kemal::WebSocketHandler.upgrade_request?(@request) &&
          (ws_lookup = ws_route_lookup).found?
         Kemal::ParamParser.new(@request, ws_lookup.params)
       else
         Kemal::ParamParser.new(@request, route_lookup.params)
       end
     end
   end
   ```

### 4.2 `Kemal::ParamParser` Tembel Başlatma ([param_parser.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/param_parser.cr#L72-L86))
Şu an `ParamParser.new` tek bir URL parametresi okumak için bile `@url.dup`, `@query`, `@body`, `@json`, `@files`, `@all_files` olmak üzere 6 nesneyi peşinen allocate ediyor.

**Yeni yapı:**
- `@url`: Boşsa `Hash(String, String)` tahsisi/dup yapılmaz (`url.empty? ? nil : url.dup`), ilk `params.url` erişiminde gerekirse boş hash döndürülür.
- `@query : HTTP::Params? = nil`
- `@body : HTTP::Params? = nil`
- `@json : Hash(String, AllParamTypes)? = nil`
- `@files : Hash(String, FileUpload)? = nil`
- `@all_files : Hash(String, Array(FileUpload))? = nil`
- `cleanup_temporary_files` yalnızca `@files || @all_files` varsa çalışır (zaten hiç upload parse edilmemişse anında `return`).
- `PARTS` makrosu:
  ```crystal
  def {{ method.id }}
    if parsed = @{{ method.id }}
      return parsed if @{{ method.id }}_parsed
    end
    parse_{{ method.id }}
    @{{ method.id }}_parsed = true
    @{{ method.id }}.not_nil!
  end
  ```
  Örneğin `POST /users/:id?expand=true` sadece `url`, `query` ve `json` kullandığında `@body`, `@files`, `@all_files` **hiç allocate edilmez**. Sadece `params.url["id"]` okuyan bir `GET /users/:id` ise `@query`, `@body`, `@json`, `@files`, `@all_files`'tan **5 nesneyi birden** tasarruf eder.

### 4.3 `FilterHandler` Sıfır-Tahsisli Anahtar ve Hızlı Erken Çıkış ([filter_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/filter_handler.cr))
- **Sorun:** Her istekte `FilterHandler.filter_key(verb, type)` -> `"#{type}/#{verb}"` ile en az 4 geçici String allocate ediliyor.
- **Çözüm:**
  - `alias FilterKey = {Symbol, String}` (Crystal'da `Tuple(Symbol, String)` value type'tır; **stack üzerinde yaşar, heap tahsisi = 0 byte**).
  - Ek olarak `FilterHandler` üzerinde `@has_any_filters : Bool` tutulur; `tree=` ile sıfırlanır, `_add_route_filter` veya `register_router_filters` ile `true` olur. Uygulamada filtre yoksa `call` doğrudan `return call_next(context)` yapabilir (veya `FilterHandler` yalnızca filtre eklendiğinde zincire girer — ki mevcut kod zaten lazy ekliyor, ancak spec'ler arası `tree=` sonrası dizi boşalsa bile fast-path korur).

---

## 5. Alt Tasarım 1.4 — Non-Raising 404 / 405 Dispatch

**Hedef dosyalar:** [src/kemal/route_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/route_handler.cr), [src/kemal/exception_handler.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/exception_handler.cr), [src/kemal/config.cr](file:///c:/Users/dsi/source/repos/kalpak/src/kemal/config.cr)

### 5.1 Tasarım
Crystal'da `raise` çağrısı `libunwind` ile stack frame taraması ve `Exception` + backtrace array tahsisi yapar. Yoğun 404/tarayıcı trafiğinde önemli CPU maliyeti oluşturur.

- `ExceptionHandler` içindeki `render_not_found(context)`, `render_method_not_allowed(context, allowed)` ve `render_custom_status(context)` metodları `internal` / `package-level` yardımcıya çıkarılır.
- `Kemal.config.setup` sırasında `always_rescue == true` ise `RouteHandler` üzerinde `@direct_error_handler : ExceptionHandler? = handler` bağlanır (aksi halde `nil`).
- `RouteHandler#process_request`:
  - Eşleşme yok ve `allowed.empty?`: Eğer `@direct_error_handler` set ise exception fırlatmak yerine doğrudan `error_handler.handle_route_not_found(context)` çağrılır; `nil` ise (ör. `RouteHandler::INSTANCE.call(ctx)` standalone testinde) mevcut `raise Kemal::Exceptions::RouteNotFound.new(context)` korunur.
  - `405 Method Not Allowed` ve `CustomException` için aynı mekanizma uygulanır.
  - Güvenlik gereği nadiren oluşan `400 BadRequest` (malformed target/method) mevcut `raise` yolunda kalabilir (sıcak yol değildir).

---

## 6. PR Bazlı Uygulama Planı ve Doğrulama Kapısı

Her PR kendi başına derlenebilir, tüm `spec/` testlerini geçer ve `benchmarks/alloc_profile.cr` üzerinde önceki PR'a göre ölçülebilir iyileşme gösterir:

| PR | Kapsam | Etkilenen Dosyalar | Beklenen Etki | Doğrulama |
| :--- | :--- | :--- | :--- | :--- |
| **PR-1: Allocation Diyeti** | Lazy `Context#@store`, lazy `ParamParser` alanları, streaming `env.json`, `params` içinde gereksiz `ws_route_lookup` kaldırma | `ext/context.cr`, `param_parser.cr` | İstek başına **~5–8 Hash/String tahsisi düşer**; `env.json` sıfır ara string | `crystal spec` + `alloc_profile` |
| **PR-2: Middleware Fast-Paths** | `WebSocketHandler` `@has_routes` kapısı, `StaticFileHandler` başlangıç indeksi / erken dönüş | `websocket_handler.cr`, `static_file_handler.cr` | API yollarında **`stat()` syscall ve `/ws` radix araması = 0** | `crystal spec` + `alloc_profile` |
| **PR-3: Init & Filter Çekişme Temizliği** | `InitHandler` sharded `@in_flight` + ticker `Date`; `FilterHandler` tuple key `{Symbol, String}` | `init_handler.cr`, `filter_handler.cr` | Çok çekirdekte cache-line bouncing biter; filtre varsa 4 String/req kalkar | `KEMAL_SPEC_WORKERS=4 crystal spec` |
| **PR-4: Method-Indexed Hibrit Router** | `HTTPMethod` enum, static `Hash` tablosu, lock-free okuma, dinamik trie `struct RouteMatch`, `LRUCache`/`Mutex` kaldırma | `route_handler.cr`, `helpers/utils.cr`, `ext/context.cr` | **Tek çekirdek +2x req/s**, `@cache_mutex` ve `"/METHOD/path"` tahsisi tamamen kalkar | `crystal spec` + `KEMAL_SPEC_WORKERS=4 crystal spec` + `benchmarks/run.sh` |
| **PR-5: Non-Raising 404/405 Dispatch** | `Config#setup` üzerinden `RouteHandler -> ExceptionHandler` direkt error dispatch | `route_handler.cr`, `exception_handler.cr`, `config.cr` | 404/405 yollarında **stack unwind maliyeti = 0** | `crystal spec` + `alloc_profile` (`kemal_api_404`, `kemal_api_405`) |

### Her PR İçin Zorunlu Kabul Kapısı
```bash
# 1. Tüm fonksiyon ve güvenlik testleri (tek ve çok çekirdek)
crystal spec
KEMAL_SPEC_WORKERS=4 crystal spec

# 2. Linter
crystal tool format --check src/ spec/ benchmarks/
./bin/ameba

# 3. Allocation ve throughput regresyon kontrolü
crystal build --release --no-debug benchmarks/alloc_profile.cr -o bin/bench_alloc
./bin/bench_alloc --json > bin/bench_results/after.json
```
