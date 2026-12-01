require "radix"

module Kemal
  # Small, private LRU cache used by the router to avoid full cache clears
  # when many distinct paths are accessed. Keeps get/put at O(1).
  # This is intentionally minimal and file-local to avoid API surface.
  class LRUCache(K, V)
    # Doubly-linked list node
    class Node(K, V)
      property key : K
      property value : V
      property prev : Node(K, V)?
      property next : Node(K, V)?

      def initialize(@key : K, @value : V)
        @prev = nil
        @next = nil
      end
    end

    @capacity : Int32
    @map : Hash(K, Node(K, V))
    @head : Node(K, V)? # most-recent
    @tail : Node(K, V)? # least-recent

    def initialize(@capacity : Int32)
      @map = Hash(K, Node(K, V)).new
      @head = nil
      @tail = nil
    end

    def size : Int32
      @map.size
    end

    def get(key : K) : V?
      if node = @map[key]?
        move_to_front(node)
        return node.value
      end
      nil
    end

    def put(key : K, value : V) : Nil
      if node = @map[key]?
        node.value = value
        move_to_front(node)
        return
      end

      # Evict before adding to avoid unnecessary hash resize
      evict_if_at_capacity

      node = Node(K, V).new(key, value)
      @map[key] = node
      insert_front(node)
    end

    def delete(key : K) : Nil
      node = @map.delete(key)
      return unless node

      prev = node.prev
      nxt = node.next

      if prev
        prev.next = nxt
      else
        @head = nxt
      end

      if nxt
        nxt.prev = prev
      else
        @tail = prev
      end
    end

    private def insert_front(node : Node(K, V))
      node.prev = nil
      node.next = @head
      @head.try(&.prev=(node))
      @head = node
      @tail = node if @tail.nil?
    end

    private def move_to_front(node : Node(K, V))
      return if node == @head

      # unlink
      prev = node.prev
      nxt = node.next
      prev.try(&.next=(nxt))
      nxt.try(&.prev=(prev))

      # fix tail if needed
      if node == @tail
        @tail = prev
      end

      insert_front(node)
    end

    private def evict_if_at_capacity
      return if @map.size < @capacity

      if lru = @tail
        # unlink tail
        prev = lru.prev
        if prev
          prev.next = nil
          @tail = prev
        else
          # only one element
          @head = nil
          @tail = nil
        end
        @map.delete(lru.key)
      end
    end
  end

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

  # Stack-allocated match result for the hot request path, holding up to 4 URL
  # params inline so static and typical parametric routes avoid heap allocations.
  struct RouteMatch
    MAX_INLINE_PARAMS = 4

    property route : Route?
    @inline_params = StaticArray({String, String}, 4).new({"", ""})
    @inline_count : UInt8 = 0_u8
    @overflow_params : Array({String, String})? = nil

    def initialize(@route : Route? = nil)
    end

    def found? : Bool
      !@route.nil?
    end

    def payload : Route
      @route.not_nil!
    end

    def param_count : Int32
      @inline_count.to_i32 + (@overflow_params.try(&.size) || 0)
    end

    def add_param(key : String, value : String) : Nil
      if @inline_count < MAX_INLINE_PARAMS
        @inline_params[@inline_count] = {key, value}
        @inline_count += 1_u8
      else
        (@overflow_params ||= [] of {String, String}) << {key, value}
      end
    end

    def truncate_params(count : Int32) : Nil
      if count <= MAX_INLINE_PARAMS
        @inline_count = count.to_u8
        @overflow_params.try(&.clear)
      elsif overflow = @overflow_params
        target = count - MAX_INLINE_PARAMS
        while overflow.size > target
          overflow.pop
        end
      end
    end

    def build_params_hash? : Hash(String, String)?
      overflow = @overflow_params
      overflow_size = overflow ? overflow.size : 0
      return nil if @inline_count == 0_u8 && overflow_size == 0

      cap = @inline_count.to_i32 + overflow_size
      hash = Hash(String, String).new(initial_capacity: cap)
      @inline_count.to_i32.times do |i|
        k, v = @inline_params.unsafe_fetch(i)
        hash[k] = v
      end
      if overflow
        overflow.each { |k, v| hash[k] = v }
      end
      hash
    end

    def build_params_hash : Hash(String, String)
      build_params_hash? || ({} of String => String)
    end

    def self.from_radix(result : Radix::Result(Route)) : RouteMatch
      return RouteMatch.new unless result.found?

      match = RouteMatch.new(result.payload)
      result.params.each do |k, v|
        match.add_param(k, v)
      end
      match
    end
  end

  class RouteHandler
    include HTTP::Handler

    private KNOWN_METHOD_COUNT = 8
    private KNOWN_METHOD_NAMES = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "QUERY"}

    # Zero-allocation segment trie for standard `:param` and `*glob` routes.
    private class DynamicTrie
      private class Node
        property route : Route?
        property param_name : String
        getter literal_children : Array({String, Node})
        property param_child : Node?
        property glob_child : Node?

        def initialize(@param_name : String = "")
          @route = nil
          @literal_children = [] of {String, Node}
          @param_child = nil
          @glob_child = nil
        end
      end

      @root = Node.new

      def self.standard_dynamic_path?(path : String) : Bool
        return false unless path.starts_with?('/')

        trimmed = path.size > 1 && path.ends_with?('/') ? path[0...-1] : path
        parts = trimmed[1..].split('/')
        parts.each_with_index do |seg, idx|
          return false if seg.empty? && parts.size > 1
          if seg.starts_with?(':')
            name = seg[1..]
            return false if name.empty? || name.includes?(':') || name.includes?('*')
          elsif seg.starts_with?('*')
            return false unless idx == parts.size - 1
            name = seg[1..]
            return false if name.includes?(':') || name.includes?('*')
          else
            return false if seg.includes?(':') || seg.includes?('*')
          end
        end
        true
      end

      def add(path : String, route : Route) : Bool
        trimmed = path.size > 1 && path.ends_with?('/') ? path[0...-1] : path
        segments = trimmed == "/" ? ([] of String) : trimmed[1..].split('/')

        node = @root
        segments.each do |seg|
          if seg.starts_with?(':')
            name = seg[1..]
            if child = node.param_child
              return false if child.param_name != name
              node = child
            else
              child = Node.new(name)
              node.param_child = child
              node = child
            end
          elsif seg.starts_with?('*')
            name = seg[1..]
            return false if node.glob_child
            glob = Node.new(name)
            glob.route = route
            node.glob_child = glob
            return true
          else
            found = nil.as(Node?)
            node.literal_children.each do |lit, child|
              if lit == seg
                found = child
                break
              end
            end
            unless found
              found = Node.new
              node.literal_children << {seg, found}
            end
            node = found
          end
        end

        return false if node.route
        node.route = route
        true
      end

      def find(path : String) : RouteMatch
        match = RouteMatch.new
        return match unless path.starts_with?('/')

        bytes = path.to_slice
        effective_end = bytes.size > 1 && bytes.unsafe_fetch(bytes.size - 1) == '/'.ord.to_u8 ? bytes.size - 1 : bytes.size
        match_node(@root, path, bytes, 1, effective_end, pointerof(match))
        match
      end

      def matches?(path : String) : Bool
        return false unless path.starts_with?('/')

        bytes = path.to_slice
        effective_end = bytes.size > 1 && bytes.unsafe_fetch(bytes.size - 1) == '/'.ord.to_u8 ? bytes.size - 1 : bytes.size
        matches_node?(@root, bytes, 1, effective_end)
      end

      private def match_node(node : Node, path : String, bytes : Bytes, pos : Int32, effective_end : Int32, match : Pointer(RouteMatch)) : Bool
        if pos >= effective_end
          if r = node.route
            match.value.route = r
            return true
          end
          if glob = node.glob_child
            if r = glob.route
              match.value.route = r
              match.value.add_param(glob.param_name, "")
              return true
            end
          end
          return false
        end

        seg_end = pos
        slash = '/'.ord.to_u8
        while seg_end < effective_end && bytes.unsafe_fetch(seg_end) != slash
          seg_end += 1
        end
        seg_len = seg_end - pos
        next_pos = seg_end < effective_end ? seg_end + 1 : effective_end
        seg_slice = bytes[pos, seg_len]

        node.literal_children.each do |lit, child|
          if lit.to_slice == seg_slice
            return true if match_node(child, path, bytes, next_pos, effective_end, match)
          end
        end

        if param = node.param_child
          saved = match.value.param_count
          match.value.add_param(param.param_name, path.byte_slice(pos, seg_len))
          return true if match_node(param, path, bytes, next_pos, effective_end, match)
          match.value.truncate_params(saved)
        end

        if glob = node.glob_child
          if r = glob.route
            if pos < bytes.size
              match.value.route = r
              match.value.add_param(glob.param_name, path.byte_slice(pos))
              return true
            end
          end
        end

        false
      end

      private def matches_node?(node : Node, bytes : Bytes, pos : Int32, effective_end : Int32) : Bool
        if pos >= effective_end
          return !node.route.nil? || !node.glob_child.try(&.route).nil?
        end

        seg_end = pos
        slash = '/'.ord.to_u8
        while seg_end < effective_end && bytes.unsafe_fetch(seg_end) != slash
          seg_end += 1
        end
        seg_len = seg_end - pos
        next_pos = seg_end < effective_end ? seg_end + 1 : effective_end
        seg_slice = bytes[pos, seg_len]

        node.literal_children.each do |lit, child|
          if lit.to_slice == seg_slice
            return true if matches_node?(child, bytes, next_pos, effective_end)
          end
        end

        if param = node.param_child
          return true if matches_node?(param, bytes, next_pos, effective_end)
        end

        if glob = node.glob_child
          return true if glob.route && pos < bytes.size
        end

        false
      end
    end

    INSTANCE = new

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

    def routes : Radix::Tree(Route)
      @routes_getter_used = true
      @routes
    end

    getter cached_routes
    property direct_error_handler : ExceptionHandler?

    # Setter is synchronized for thread-safety when specs reset the cache.
    def cached_routes=(cache : LRUCache(String, Radix::Result(Route)))
      @cache_mutex.synchronize { @cached_routes = cache }
    end

    # Rebuilds the verb index and fast route tables, so a tree handed over
    # wholesale advertises and serves the routes it already carries.
    def routes=(routes : Radix::Tree(Route))
      reset_fast_tables
      @routes = routes
      rebuild_fast_tables(routes.root)
    end

    def initialize
      @routes = Radix::Tree(Route).new
      @registered_methods = Set(String).new
      @registered_methods_mask = 0_u8
      @static_routes = StaticArray(Hash(String, Route), KNOWN_METHOD_COUNT).new { Hash(String, Route).new }
      @static_slash_routes = StaticArray(Hash(String, Route), KNOWN_METHOD_COUNT).new { Hash(String, Route).new }
      @dynamic_routes = StaticArray(Array(Route)?, KNOWN_METHOD_COUNT).new(nil)
      @dynamic_tries = StaticArray(DynamicTrie?, KNOWN_METHOD_COUNT).new(nil)
      @dynamic_fallbacks = StaticArray(Radix::Tree(Route)?, KNOWN_METHOD_COUNT).new(nil)
      @custom_static_routes = Hash(String, Hash(String, Route)).new
      @custom_dynamic_trees = Hash(String, Radix::Tree(Route)).new
      @routes_getter_used = false
      @direct_error_handler = nil
      @cached_routes = LRUCache(String, Radix::Result(Route)).new(Kemal.config.max_route_cache_size)
      @cache_mutex = Mutex.new
    end

    private def reset_fast_tables : Nil
      @registered_methods.clear
      @registered_methods_mask = 0_u8
      KNOWN_METHOD_COUNT.times do |i|
        @static_routes.unsafe_fetch(i).clear
        @static_slash_routes.unsafe_fetch(i).clear
        @dynamic_routes[i] = nil
        @dynamic_tries[i] = nil
        @dynamic_fallbacks[i] = nil
      end
      @custom_static_routes.clear
      @custom_dynamic_trees.clear
      @routes_getter_used = false
    end

    private def rebuild_fast_tables(node : Radix::Node(Route)) : Nil
      if payload = node.payload?
        index_route(payload.method, payload.path, payload)
      end
      node.children.each { |child| rebuild_fast_tables(child) }
    end

    def call(context : HTTP::Server::Context)
      process_request(context)
    end

    # Adds a given route to routing tree.
    def add_route(method : String, path : String, filters : FilterHandler::ScopedFilters? = nil, &handler : HTTP::Server::Context -> _)
      add_to_radix_tree method, path, Route.new(method, path, filters, &handler)
      # A HEAD request served through the GET fallback is cached under the HEAD
      # key. A HEAD route registered for that path afterwards has to drop that
      # entry or the stale fallback keeps winning - and it now also decides which
      # verb scoped filters and only/exclude rules apply. Only the one key is
      # dropped, so the rest of the cache and its capacity survive.
      if method == "HEAD"
        @cache_mutex.synchronize { @cached_routes.delete(radix_path(method, path)) }
      end
    end

    # Lock-free hot-path route lookup returning a stack-allocated `RouteMatch`.
    # Falls back to `@routes` only when a caller has touched the raw `routes` getter.
    def lookup_match(verb : String, path : String) : RouteMatch
      return RouteMatch.new unless Utils.path_starts_with_slash?(path)

      method = RouteHandler.classify_method(verb)
      if method != HTTPMethod::OTHER
        match = lookup_known_method(method, path)
        return match if match.found?

        if method == HTTPMethod::HEAD
          match = lookup_known_method(HTTPMethod::GET, path)
          return match if match.found?
        end
      else
        return RouteMatch.new unless Utils.valid_method?(verb)

        if static_map = @custom_static_routes[verb]?
          if route = static_map[path]?
            return RouteMatch.new(route)
          end
        end
        if tree = @custom_dynamic_trees[verb]?
          res = tree.find(path)
          return RouteMatch.from_radix(res) if res.found?
        end
      end

      if @routes_getter_used
        res = @routes.find(radix_path(verb, path))
        return RouteMatch.from_radix(res) if res.found?
      end

      RouteMatch.new
    end

    # Looks up the route from the Radix::Tree for the first time and caches to improve performance.
    # Cache access is synchronized so multiple fibers can call this concurrently.
    #
    # A method and path that cannot both be believed - see `Utils.routable?` - resolve
    # to no route at all rather than to the one their run-together key happens to name.
    def lookup_route(verb : String, path : String)
      return Radix::Result(Route).new unless Utils.routable?(verb, path)

      lookup_path = radix_path(verb, path)

      @cache_mutex.synchronize do
        if cached_route = @cached_routes.get(lookup_path)
          return cached_route
        end
      end

      route = @routes.find(lookup_path)

      if verb == "HEAD" && !route.found?
        # On HEAD requests, implicitly fallback to running the GET handler.
        get_lookup_path = radix_path("GET", path)
        get_route = @routes.find(get_lookup_path)
        # Cache the HEAD->GET fallback result using the original HEAD lookup_path
        if get_route.found?
          @cache_mutex.synchronize { @cached_routes.put(lookup_path, get_route) }
        end
        route = get_route
      elsif route.found?
        @cache_mutex.synchronize { @cached_routes.put(lookup_path, route) }
      end

      route
    end

    def allowed_methods(path : String) : Array(String)
      methods = [] of String

      if @registered_methods_mask != 0_u8 && Utils.path_starts_with_slash?(path)
        {% for method in HTTP_METHODS %}
          m = RouteHandler.classify_method({{ method.upcase }})
          if ((@registered_methods_mask & (1_u8 << m.value)) != 0_u8) && has_known_route?(m, path)
            methods << {{ method.upcase }}
            {% if method == "get" %}
              methods << "HEAD"
            {% end %}
          end
        {% end %}

        # There is no `head` route DSL verb, but `add_route` accepts one, so a
        # `HEAD` route standing on its own still has to be advertised.
        if !methods.includes?("HEAD") && ((@registered_methods_mask & (1_u8 << HTTPMethod::HEAD.value)) != 0_u8) &&
           has_known_route?(HTTPMethod::HEAD, path)
          methods << "HEAD"
        end
      end

      if !methods.includes?("GET") && Kemal::WebSocketHandler::INSTANCE.has_routes? && Kemal::WebSocketHandler::INSTANCE.lookup_ws_route(path).found?
        methods.unshift("GET")
      end

      methods
    end

    # :nodoc:
    # Any route at *path*, whatever its method. `Kemal::FilterHandler` runs its
    # router filters for a request no route serves.
    def route_on_path(path : String) : Route?
      return nil unless Utils.path_starts_with_slash?(path)

      KNOWN_METHOD_COUNT.times do |i|
        next if (@registered_methods_mask & (1_u8 << i)) == 0_u8
        match = lookup_known_method(HTTPMethod.new(i.to_u8), path)
        return match.payload if match.found?
      end

      @registered_methods.each do |method|
        next if RouteHandler.classify_method(method) != HTTPMethod::OTHER
        if static_map = @custom_static_routes[method]?
          if route = static_map[path]?
            return route
          end
        end
        if tree = @custom_dynamic_trees[method]?
          lookup = tree.find(path)
          return lookup.payload if lookup.found?
        end
      end
      nil
    end

    # Processes the route if it's a match. Otherwise renders 405 when the path
    # is routed for another method, and 404 when it is not routed at all.
    private def process_request(context)
      # A filter that already answered - `halt` - leaves nothing to route and
      # nothing to advertise, so this comes before the miss handling below and
      # spares it the per-verb probe.
      return if context.response.closed?

      request = context.request
      method = request.method
      path = request.path
      classified = RouteHandler.classify_method(method)
      if (classified == HTTPMethod::OTHER && !Utils.valid_method?(method)) ||
         (!Utils.path_starts_with_slash?(path) && Utils.malformed_request_target?(method, path))
        context.response.headers["Connection"] = "close"
        raise Kemal::Exceptions::BadRequest.new
      end

      match = context.route_match
      unless match.found?
        # RFC 9110 §15.5.6: an existing resource that does not support the
        # request method is a 405, not a 404.
        allowed = allowed_methods(path)
        unless allowed.empty? || allowed.includes?(method)
          if Kemal.config.always_rescue && (eh = @direct_error_handler)
            eh.handle_method_not_allowed(context, allowed)
            return context
          end
          raise Kemal::Exceptions::MethodNotAllowed.new(context, allowed)
        end
        if Kemal.config.always_rescue && (eh = @direct_error_handler)
          eh.handle_route_not_found(context)
          return context
        end
        raise Kemal::Exceptions::RouteNotFound.new(context)
      end

      validate_query_request!(request) if classified == HTTPMethod::QUERY
      content = match.payload.handler.call(context)

      if !Kemal.config.error_handlers.empty? && Kemal.config.error_handlers.has_key?(context.response.status_code)
        raise Kemal::Exceptions::CustomException.new(context)
      end

      context.response.print(content)

      context
    end

    # RFC 10008 requires failing a QUERY request whose content lacks a media
    # type. Only the missing-header case is enforced here; rejecting
    # unsupported or unprocessable media types (415/406/422) is up to the
    # application.
    private def validate_query_request!(request : HTTP::Request)
      return unless request.method == "QUERY"
      return if request.headers["Content-Type"]?.presence
      raise Kemal::Exceptions::InvalidQueryRequest.new if request_has_body?(request)
    end

    # Body presence follows RFC 9112 message framing: Transfer-Encoding takes
    # precedence over Content-Length, and an unparsable Content-Length falls
    # back to how the request was actually framed.
    private def request_has_body?(request : HTTP::Request) : Bool
      return true if request.headers["Transfer-Encoding"]?.try(&.downcase.includes?("chunked"))
      if length = request.headers["Content-Length"]?.try(&.to_i64?)
        return length > 0
      end
      !request.body.nil?
    end

    private def radix_path(method, path)
      "/#{method}#{path}"
    end

    private def add_to_radix_tree(method, path, route)
      node = radix_path method, path
      @routes.add node, route
      index_route(method, path, route)
    end

    private def promote_dynamic_to_fallback(idx : Int32) : Nil
      @dynamic_tries[idx] = nil
      tree = Radix::Tree(Route).new
      if routes = @dynamic_routes[idx]
        routes.each { |r| tree.add(r.path, r) }
      end
      @dynamic_fallbacks[idx] = tree
    end

    private def index_route(method : String, path : String, route : Route) : Nil
      @registered_methods << method
      m = RouteHandler.classify_method(method)
      if m != HTTPMethod::OTHER
        idx = m.value.to_i32
        @registered_methods_mask |= (1_u8 << m.value)
        if path.includes?(':') || path.includes?('*')
          (@dynamic_routes[idx] ||= [] of Route) << route
          if tree = @dynamic_fallbacks[idx]
            tree.add(path, route)
          elsif DynamicTrie.standard_dynamic_path?(path)
            trie = (@dynamic_tries[idx] ||= DynamicTrie.new)
            unless trie.add(path, route)
              promote_dynamic_to_fallback(idx)
            end
          else
            promote_dynamic_to_fallback(idx)
          end
        else
          @static_routes.unsafe_fetch(idx)[path] = route
          if path != "/"
            alt = path.ends_with?('/') ? path.rchop('/') : "#{path}/"
            @static_slash_routes.unsafe_fetch(idx)[alt] = route
          end
        end
      else
        if path.includes?(':') || path.includes?('*')
          tree = (@custom_dynamic_trees[method] ||= Radix::Tree(Route).new)
          tree.add(path, route)
        else
          (@custom_static_routes[method] ||= Hash(String, Route).new)[path] = route
        end
      end
    end

    private def lookup_known_method(method : HTTPMethod, path : String) : RouteMatch
      idx = method.value.to_i32
      return RouteMatch.new if (@registered_methods_mask & (1_u8 << method.value)) == 0_u8

      if route = @static_routes.unsafe_fetch(idx)[path]?
        return RouteMatch.new(route)
      end

      if route = @static_slash_routes.unsafe_fetch(idx)[path]?
        return RouteMatch.new(route)
      end

      if trie = @dynamic_tries[idx]
        match = trie.find(path)
        return match if match.found?
      end

      if tree = @dynamic_fallbacks[idx]
        res = tree.find(path)
        return RouteMatch.from_radix(res) if res.found?
      end

      RouteMatch.new
    end

    private def has_known_route?(method : HTTPMethod, path : String) : Bool
      idx = method.value.to_i32
      return false if (@registered_methods_mask & (1_u8 << method.value)) == 0_u8
      return true if @static_routes.unsafe_fetch(idx).has_key?(path)
      return true if @static_slash_routes.unsafe_fetch(idx).has_key?(path)
      return true if @dynamic_tries[idx].try(&.matches?(path))
      return true if @dynamic_fallbacks[idx].try(&.find(path).found?)
      false
    end
  end
end
