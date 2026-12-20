# frozen_string_literal: true

# Minitest 6 no longer bundles minitest/mock. Keep bounded fault injection local
# to these tests rather than adding a gem or monkey-patching Object globally.
module ArcanaTestMethodStub
  def with_stub(receiver, name, replacement)
    singleton = receiver.singleton_class
    own = singleton.instance_methods(false).include?(name) || singleton.private_instance_methods(false).include?(name)
    private_method = singleton.private_method_defined?(name)
    original = receiver.method(name)
    singleton.send(:define_method, name) do |*args, **kwargs, &block|
      kwargs.empty? ? replacement.call(*args, &block) : replacement.call(*args, **kwargs, &block)
    end
    installed = true
    yield
  ensure
    if installed
      if own
        singleton.send(:define_method, name, original)
        singleton.send(:private, name) if private_method
      else
        singleton.send(:remove_method, name)
      end
    end
  end
end
