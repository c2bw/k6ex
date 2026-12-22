defmodule K6Ex.Query do
  @moduledoc false

  alias K6Ex.Sample

  @keys [:metric, :tags, :from_ns, :until_ns, :value, :fields]
  @operators [:==, :!=, :<, :<=, :>, :>=]
  @fields [:seq, :timestamp_ns, :metric, :value, :tags, :tags_present?, :metadata]

  defstruct [:metric, :from_ns, :until_ns, :fields, tags: %{}, value: []]

  @type t :: %__MODULE__{
          metric: String.t() | nil,
          tags: %{optional(String.t()) => term()},
          from_ns: integer() | nil,
          until_ns: integer() | nil,
          value: [{atom(), number()}],
          fields: [atom()] | nil
        }

  @spec new(keyword() | t()) :: {:ok, t()} | {:error, :invalid_query}
  def new(%__MODULE__{} = query), do: validate(query)

  def new(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and Keyword.keys(opts) -- @keys == [],
      do: validate(struct(__MODULE__, opts)),
      else: {:error, :invalid_query}
  end

  def new(_), do: {:error, :invalid_query}

  @spec matches?(t(), Sample.t()) :: boolean()
  def matches?(query, sample) do
    (is_nil(query.metric) or sample.metric == query.metric) and
      (is_nil(query.from_ns) or sample.timestamp_ns >= query.from_ns) and
      (is_nil(query.until_ns) or sample.timestamp_ns < query.until_ns) and
      Enum.all?(query.value, fn {operator, bound} -> compare(operator, sample.value, bound) end) and
      Enum.all?(query.tags, fn {key, value} ->
        is_map(sample.tags) and Map.fetch(sample.tags, key) === {:ok, value}
      end)
  end

  defp compare(:==, a, b), do: a == b
  defp compare(:!=, a, b), do: a != b
  defp compare(:<, a, b), do: a < b
  defp compare(:<=, a, b), do: a <= b
  defp compare(:>, a, b), do: a > b
  defp compare(:>=, a, b), do: a >= b

  defp valid_value?(conditions) when is_list(conditions) do
    Enum.all?(conditions, &match?({op, n} when op in @operators and is_number(n), &1))
  end

  defp valid_value?(_), do: false

  defp valid_fields?(nil), do: true

  defp valid_fields?(fields) when is_list(fields) and fields != [] do
    Enum.all?(fields, &(&1 in @fields)) and Enum.uniq(fields) == fields
  end

  defp valid_fields?(_), do: false

  defp json_value?(value) when is_binary(value), do: String.valid?(value)
  defp json_value?(value) when is_list(value), do: Enum.all?(value, &json_value?/1)

  defp json_value?(value) when is_map(value) do
    Enum.all?(value, fn {key, item} ->
      is_binary(key) and String.valid?(key) and json_value?(item)
    end)
  end

  defp json_value?(value), do: is_nil(value) or is_boolean(value) or is_number(value)

  defp validate(query) do
    if (is_nil(query.metric) or is_binary(query.metric)) and
         (is_nil(query.from_ns) or is_integer(query.from_ns)) and
         (is_nil(query.until_ns) or is_integer(query.until_ns)) and
         (is_nil(query.from_ns) or is_nil(query.until_ns) or query.from_ns <= query.until_ns) and
         valid_value?(query.value) and valid_fields?(query.fields) and is_map(query.tags) and
         Enum.all?(query.tags, fn {key, value} ->
           is_binary(key) and String.valid?(key) and json_value?(value)
         end),
       do: {:ok, query},
       else: {:error, :invalid_query}
  end
end
