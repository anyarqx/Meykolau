--!strict
export const limit = 3
export function below(n: number): number?
	return if n < limit then n else nil
end
export type Limit = number
