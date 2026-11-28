// Gym - Parse, step_6 "Look up new foods in USDA FoodData Central (max 10)"
// Inputs: missing     = {{step_4['output'].rows[0].missing_foods}}
//         fdc_api_key = your FoodData Central key (DEMO_KEY is heavily rate-limited)
// Never throws: problems are returned as flags so gym_apply_parse sets status = 'needs_review'.
const CAP = 10;
const MASS_OR_VOLUME = new Set(['g','gram','grams','gr','kg','kilogram','kilograms','mg','oz','ounce','ounces',
  'lb','lbs','pound','pounds','ml','milliliter','milliliters','millilitre','millilitres','l','liter','liters',
  'litre','litres','tsp','teaspoon','teaspoons','tbsp','tablespoon','tablespoons','cup','cups','fl oz','fl_oz',
  'fluid ounce','fluid ounces','serving','servings']);
// Same rule as gym_unit_norm in the database: lower-case, trim, drop a trailing "." then a trailing "s".
const canon = (u) => String(u || '').toLowerCase().trim().replace(/\.$/, '').replace(/s$/, '');
const r2 = (x) => Math.round(x * 100) / 100;

function nutrient(food, numbers, unit) {
  for (const n of numbers) {
    const hit = (food.foodNutrients || []).find(z =>
      String(z.nutrientNumber) === n && z.value != null &&
      (!unit || String(z.unitName || '').toLowerCase() === unit));
    if (hit) return Number(hit.value);
  }
  return null;
}

export const code = async (inputs) => {
  let missing = inputs.missing;
  if (typeof missing === 'string') { try { missing = JSON.parse(missing); } catch { missing = []; } }
  if (!Array.isArray(missing)) missing = [];
  const key = inputs.fdc_api_key || 'DEMO_KEY';
  const new_foods = [];
  const not_found = [];
  const errors = [];

  for (const item of missing.slice(0, CAP)) {
    try {
      const branded = !!(item.brand && String(item.brand).trim());
      const res = await fetch('https://api.nal.usda.gov/fdc/v1/foods/search?api_key=' + encodeURIComponent(key), {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          query: branded ? item.brand + ' ' + item.name : item.name,
          pageSize: 5,
          dataType: branded ? ['Branded'] : ['Foundation', 'SR Legacy', 'Survey (FNDDS)'],
        }),
      });
      if (!res.ok) throw new Error('FoodData Central HTTP ' + res.status);
      const data = await res.json();
      const food = (data.foods || []).find(f => nutrient(f, ['208', '958', '957'], 'kcal') != null);
      if (!food) { not_found.push(item.name); continue; }

      // FoodData Central nutrients are per 100 g (per 100 ml for liquid branded foods).
      const per100 = {
        calories: nutrient(food, ['208', '958', '957'], 'kcal'),
        protein_g: nutrient(food, ['203']) ?? 0,
        carbs_g: nutrient(food, ['205']) ?? 0,
        fat_g: nutrient(food, ['204']) ?? 0,
      };
      const baseUnit = /^(ml|mlt)$/i.test(String(food.servingSizeUnit || '')) ? 'ml' : 'g';
      let serving_size = 100, serving_unit = baseUnit, scale = 1;

      // Count units ("3 eggs", "2 slices"): store a one-portion row if USDA has a matching portion weight.
      const unitWord = canon(item.unit);
      if (unitWord && !MASS_OR_VOLUME.has(String(item.unit).toLowerCase().trim())) {
        const portions = (food.foodMeasures || [])
          .filter(m => m.gramWeight > 0)
          .map(m => ({ text: String(m.disseminationText || '').toLowerCase(), grams: Number(m.gramWeight) }));
        if (branded && food.householdServingFullText && food.servingSize > 0 && baseUnit === 'g') {
          portions.push({ text: String(food.householdServingFullText).toLowerCase(), grams: Number(food.servingSize) });
        }
        const match = portions.find(p => p.text.includes(unitWord)) ||
                      (['piece', 'item', 'whole', 'each'].includes(unitWord) ? portions[0] : undefined);
        if (match) { serving_size = 1; serving_unit = unitWord; scale = match.grams / 100; }
      }

      new_foods.push({
        name: String(item.name).toLowerCase().trim(),
        brand: String(item.brand || '').toLowerCase().trim(),
        serving_size, serving_unit,
        calories: r2(per100.calories * scale),
        protein_g: r2(per100.protein_g * scale),
        carbs_g: r2(per100.carbs_g * scale),
        fat_g: r2(per100.fat_g * scale),
        source_url: 'https://fdc.nal.usda.gov/food-details/' + food.fdcId + '/nutrients',
      });
    } catch (e) {
      errors.push(item.name + ': ' + (e && e.message ? e.message : String(e)));
      not_found.push(item.name);
    }
  }

  return {
    new_foods,
    lookup: { over_cap: Math.max(0, missing.length - CAP), not_found, errors },
  };
};
