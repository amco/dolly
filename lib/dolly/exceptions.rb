module Dolly
  class ResourceNotFound < RuntimeError
    def to_s
      'The document was not found.'
    end
  end

  class ServerError < RuntimeError
    def initialize msg
      @msg = msg
    end

    def to_s
      "There has been an error on the couchdb server: #{@msg.inspect}"
    end
  end

  class InvalidMangoOperatorError < RuntimeError
    def initialize msg
      @msg = msg
    end

    def to_s
      "Invalid Mango operator: #{@msg.inspect}"
    end
  end

  class BulkError < RuntimeError
    def intialize(error:, reason:, obj:)
      @error = error
      @reason = reason
      @obj = obj
    end

    def to_s
      "#{@error} on #{@obj} because #{@reason}."
    end
  end

  class MissingSlugableProperties < RuntimeError
    def initialize(properties)
      @properties = properties.join(', ')
    end

    def to_s
      "Missing slugable: #{@properties}."
    end
  end

  class PoolTimeoutError < RuntimeError
    attr_reader :size, :timeout

    def initialize(size, timeout)
      @size = size
      @timeout = timeout
      super()
    end

    def to_s
      "Timed out after #{timeout}s waiting for a CouchDB connection (pool size: #{size})."
    end
  end

  class AmbiguousWriteError < RuntimeError
    attr_reader :method, :uri, :cause

    def initialize(method:, uri:, cause:)
      @method = method
      @uri = uri
      @cause = cause
      super()
    end

    def to_s
      "Ambiguous #{method.upcase} to #{uri} after #{cause.class}: #{cause.message}. " \
        'The request may or may not have been applied.'
    end
  end

  class PartitionedDataBaseExpectedError < RuntimeError; end
  class IndexNotFoundError < RuntimeError; end
  class InvalidConfigFileError < RuntimeError; end
  class InvalidProperty < RuntimeError; end
  class DocumentInvalidError < RuntimeError; end
end
